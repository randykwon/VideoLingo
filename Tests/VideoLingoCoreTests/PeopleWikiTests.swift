import Foundation
import Testing
@testable import VideoLingoCore

struct PeopleWikiTests {
    let a = UUID(), b = UUID(), c = UUID()
    var bank: FaceBank { FaceBank(people: [.init(id: a, name: "홍길동", profile: .init(occupation: "배우", summary: "소개")), .init(id: b, name: "김철수"), .init(id: c)]) }
    func source(_ id: String, _ title: String = "방송 [1회]") -> PeopleWiki.Source { .init(id: id, url: "https://www.youtube.com/watch?v=\(id)", title: title, channel: "채널", date: "20270101") }
    func clip(_ source: String, _ start: Double, _ length: Double = 5, _ text: String = "") -> PeopleWiki.Clip { .init(source: source, start: start, end: start + length, text: text) }

    @Test func keepsClipsFromManyVideos() {
        var wiki = PeopleWiki()
        #expect(wiki.add([clip("x", 0), clip("x", 30)], from: source("x"), to: a).isEmpty)
        #expect(wiki.add([clip("x", 2)], from: source("x"), to: a).count == 1, "겹치는 대목은 다시 넣지 않음")
        #expect(wiki.add((0..<14).map { clip("y", Double($0) * 30, Double($0 % 5 + 3)) }, from: source("y"), to: a).count == 4)
        #expect(wiki[a].clips.count == PeopleWiki.maxClips && wiki[a].clips.count { $0.source == "x" } == 2)
        #expect(wiki[a].sources == ["x", "y"])
    }

    @Test func mergesAndRemovesCleanly() {
        var wiki = PeopleWiki()
        wiki.add([clip("x", 0)], from: source("x"), to: a)
        wiki.add([clip("x", 60)], from: source("x"), to: b)
        wiki.add([clip("z", 0)], from: source("z"), to: c)
        wiki.edit(c, "관계") { $0.relations = [.init(person: b, kind: "동료")]; $0.body = "글" }
        wiki.edit(b, "글") { $0.aliases = ["철수"]; $0.body = "둘째" }
        #expect(wiki.together(with: a).map(\.person) == [b])
        #expect(wiki.merge([a, b], into: a).isEmpty)
        #expect(wiki[a].clips.count == 2 && wiki[a].aliases == ["철수"] && wiki[a].body == "둘째" && wiki.pages[b] == nil)
        #expect(wiki[c].relations == [.init(person: a, kind: "동료")])
        #expect(wiki.remove([a]).count == 2)
        #expect(wiki[c].relations.isEmpty && wiki.sources.keys.sorted() == ["z"])
    }

    @Test func findsPeople() {
        var wiki = PeopleWiki()
        wiki.edit(a, "편집") { $0.aliases = ["길동이"]; $0.tags = ["사극"]; $0.body = "[[철수]]와 친구" }
        wiki.edit(b, "편집") { $0.aliases = ["철수"]; $0.affiliation = "한국대" }
        #expect(wiki.search("사극", in: bank).map(\.id) == [a] && wiki.search("#사극 배우", in: bank).map(\.id) == [a] && wiki.search("#배우", in: bank).isEmpty)
        #expect(wiki.search("한국대", in: bank).map(\.id) == [b] && wiki.search("", in: bank).count == 3)
        #expect(wiki.person(called: "길동이", in: bank)?.id == a && wiki.person(called: "없음", in: bank) == nil)
        #expect(wiki.backlinks(to: b, in: bank) == [a])
    }

    @Test func writesDocuments() throws {
        var wiki = PeopleWiki()
        wiki.add([clip("x", 65, 5, "안녕\n하세요")], from: source("x"), to: a)
        wiki.add([], from: source("x"), to: b)
        wiki.edit(a, "편집") { $0.tags = ["주연 배우"]; $0.body = "본문"; $0.aliases = [#"별"명"#] }
        let files = wiki.documents(bank)
        let page = try #require(files["홍길동.md"])
        #expect(files.count == 4 && files["인물 목록.md"]?.contains("[[홍길동]] — 배우 (클립 1개)") == true)
        #expect(page.contains(#"aliases: ["별\"명"]"#) && page.contains(#"tags: ["주연-배우"]"#) && page.contains("&t=65s") && page.contains("“안녕 하세요”"))
        #expect(page.contains("[[김철수]] — 영상 1편") && page.contains("](https://www.youtube.com/watch?v=x) · 채널 · 2027-01-01"))
        // 이름이 같거나 경로로 읽힐 이름도 저마다 다른 안전한 파일이 됩니다.
        let odd = FaceBank(people: [.init(name: "Lee"), .init(name: "lee"), .init(name: "../x/y"), .init(name: "인물 목록")])
        let names = PeopleWiki.fileNames(odd).values
        #expect(Set(names.map { $0.lowercased() }).count == 4 && !names.contains { $0.contains("/") || $0.hasPrefix(".") || $0 == "인물 목록" })
        #expect(try JSONDecoder().decode(PeopleWiki.self, from: JSONEncoder().encode(wiki)) == wiki)
    }

    @Test func recordsChangesOnce() {
        var wiki = PeopleWiki()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        wiki.edit(a, "본문 고침", now: now) { $0.body = "1" }
        wiki.edit(a, "본문 고침", now: now + 60) { $0.body = "2" }
        wiki.edit(a, "본문 고침", now: now + 70) { $0.body = "2" }
        #expect(wiki[a].changes == [.init(at: now + 60, what: "본문 고침")])
    }

    // 사람 0은 늘 말하고 사람 1은 듣기만 합니다. 몇 대목의 목소리는 화면 밖의 다른 사람입니다.
    @Test func harvestsOnlyMatchingVoices() {
        let lines = (0..<12).map { HighlightReel.Line(start: Double($0) * 25, end: Double($0) * 25 + 5, text: "말") }
        let faces = lines.indices.flatMap { [CastEngine.Face(line: $0, embedding: [1, 0], quality: 0.8, lips: 0.05), .init(line: $0, embedding: [0, 1], quality: 0.9, lips: 0.001)] }
        let groups = [Array(stride(from: 0, to: 24, by: 2)), Array(stride(from: 1, to: 24, by: 2))]
        let voices: [[Float]] = lines.indices.map { $0 < 9 ? [1, Float($0) * 0.01, 0] : [0, 0, 1] }
        let found = PeopleHarvest.people(lines, faces: faces, groups: groups, voices: voices)
        #expect(found.count == 1 && found[0].lines.count == 12 && found[0].clips.count == 4 && found[0].clips.allSatisfy { $0 < 9 })
        #expect((FaceBank.alike(found[0].print, [1, 0, 0]) ?? 0) > 0.95)
        let mixed = PeopleHarvest.people(lines, faces: faces, groups: groups, voices: lines.indices.map { i in (0..<12).map { $0 == i ? 1 : 0 } })
        #expect(mixed.count == 1 && mixed[0].clips.isEmpty && mixed[0].print.isEmpty, "목소리가 제각각이면 얼굴만")
    }

    @Test func spreadsSamples() {
        let lines = (0..<100).map { HighlightReel.Line(start: Double($0) * 10, end: Double($0) * 10 + ($0 % 2 == 0 ? 14 : 1), text: "") }
        let found = PeopleHarvest.sample(lines, limit: 10)
        #expect(found.count == 10 && found.last!.start >= 800 && found.allSatisfy { $0.end - $0.start == 10 })
        #expect(PeopleHarvest.windows(duration: 100, limit: 10).count == 10 && PeopleHarvest.windows(duration: 3, limit: 10).isEmpty)
    }

    @Test func suggestsNames() {
        let names = PeopleHarvest.names(hints: [.init(name: "박박박", isLikely: true), .init(name: "최욱", isLikely: false)], title: "매불쇼 최욱X라이너", text: "", known: ["라이너", "없는이"])
        #expect(names == ["최욱", "박박박", "라이너"])
    }

    @Test func readsCastFromText() {
        let text = "진행: 유재석, 하하\n게스트 | 이서진 (배우)\n#놀면뭐하니 #주우재\n구독과 좋아요"
        let rules = PeopleCast.listed(in: text, title: "핑계고 EP.126 | 이서진X김광규", origin: "영상 설명")
        #expect(Set(["유재석", "하하", "이서진", "주우재", "김광규"].filter { $0 != "하하" }).isSubset(of: Set(rules.map(\.name))) && rules.first { $0.name == "유재석" }?.role == "진행")
        let reply = #"{"people":[{"name":"유재석","role":"진행"},{"name":"없는사람","role":""},{"name":"유재석","role":""},{"name":"하하","role":"사장"}]}"#
        #expect(PeopleCast.read(reply, in: text, origin: "x") == [.init(name: "유재석", role: "진행", origin: "x"), .init(name: "하하", origin: "x")], "글에 없는 이름과 역할은 버림")
let source = "| 출연자 = [[유재석]], [[김종국 (가수)|김종국]]\n== 줄거리 ==\n* [[토요일]]\n== 역대 출연자 ==\n=== 이전 출연자 ===\n|-\n| [[정준하]] || [[문화방송]]\n=== 결방 ===\n== 방송 시간 ==\n| [[MBC TV]]"
        #expect(PeopleCast.wikiCast(source, origin: "w").map { $0.name + "/" + $0.role } == ["유재석/출연자", "김종국/출연자", "정준하/이전 출연자"])
        #expect(Set(PeopleCast.listed(in: "", title: "쩐의 전쟁 주우재한테 당했던 유재석ㅋㅋ 윤경호가", origin: "").map(\.name)).isSuperset(of: ["주우재", "윤경호"]))
        let names = PeopleCast.programs(title: "[놀면 뭐하니?] 유재석 레전드 모음 | MBC 20260101 방송", channel: "놀면 뭐하니?")
        #expect(names.first == "놀면 뭐하니" && PeopleCast.programs(title: "웃음 | 핑계고 EP.12", channel: "뜬뜬").contains("핑계고"))
    }

    @Test func readsChat() {
        #expect(PeopleWikiCommand.parse("유튜브 핑계고 채널에서 나온 인물들 수집해줘") == .collect("핑계고"))
        #expect(PeopleWikiCommand.parse("https://youtu.be/7FWz3GD7dV4 여기 나온 사람들 얼굴과 목소리 모아줘") == .collect("https://youtu.be/7FWz3GD7dV4"))
        #expect(PeopleWikiCommand.parse("인물 위키에서 최욱 영상 넣어줘") == .insert("최욱"))
        #expect(PeopleWikiCommand.parse("인물 위키 열어줘") == .open(nil) && PeopleWikiCommand.parse("인물 위키에서 최욱 보여줘") == .open("최욱"))
        for text in ["최욱 나오는 장면만 모아줘", "유튜브에서 매불쇼 영상 다운로드 받아줘", "인물 위키에 넣지 마", "인물 수집은 어떻게 해?"] { #expect(PeopleWikiCommand.parse(text) == nil, "\(text)") }
    }
}
