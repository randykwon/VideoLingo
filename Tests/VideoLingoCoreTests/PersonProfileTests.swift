import Foundation
import Testing
@testable import VideoLingoCore

@Test func personInfoRequestIsUnderstood() {
    for t in ["각 인물의 정보를 찾아 줘", "인물 1 정보 찾아줘", "인물 사진으로 인터넷에서 정보를 찾아 메타정보를 매핑해줘", "출연자가 누구인지 찾아줘", "인물 정보 직접 입력할래"] {
        #expect(PersonLookup.isRequest(t), "\(t)")
        #expect(!PersonIndex.isRequest(t), "\(t)")
    }
    #expect(PersonLookup.isRequest("민지 프로필 찾아줘", named: true))
    for t in ["민지 프로필 찾아줘", "각 인물을 찾아 색인을 해줘", "인물 1 나오는 장면 찾아줘", "인물 정보를 자막으로 추가해줘", "영상 정보 알려줘", "인물 정보 지워줘"] {
        #expect(!PersonLookup.isRequest(t), "\(t)")
    }
}

@Test func askingForNamesIsUnderstood() {
    for t in ["각 인물의 이름을 찾아줘", "인물 이름 찾아줘", "인물들 이름을 찾아줘", "인물 이름 찾기", "이 사람 누구야?", "화면에 나오는 사람 이름 알려줘", "자막에서 인물 이름 찾아줘", "이 사람 이름이 뭐야", "정보 찾기를 자동으로 해줘", "정보 찾기"] {
        #expect(PersonLookup.isRequest(t), "\(t)")
    }
    for t in ["인물 2 이름 찾아줘", "인물2 이름이 뭐야", "인물 2 누구야?"] { #expect(PersonLookup.isRequest(t, named: true), "\(t)") }
    for t in ["인물 이름을 자막으로 넣어줘", "인물 이름표 추가해줘", "누가 언제 나오는지 알려줘", "인물 1 나오는 장면 찾아줘", "인물 추적해줘"] { #expect(!PersonLookup.isRequest(t, named: true), "\(t)") }
    #expect(PersonLookup.asksAboutScreen("이 사람 누구야?") && !PersonLookup.asksAboutScreen("각 인물의 이름을 찾아줘"))
}

@Test func renamingAPersonByChat() {
    let entries = ["인물 1", "인물 2", "인물 12", "유재석"].map { PersonIndex.Entry(id: UUID(), name: $0, spans: [], seconds: 1) }
    func to(_ t: String) -> String? { PersonLookup.rename(t, entries: entries).map { r in entries.first { $0.id == r.id }!.name + "→" + r.name } }
    #expect(to("인물 2 이름을 하하로 바꿔줘") == "인물 2→하하")
    #expect(to("인물12 이름을 ‘지드래곤’으로 변경해 줘") == "인물 12→지드래곤")
    #expect(to("인물 2를 송은이로 바꿔주세요") == "인물 2→송은이")
    #expect(to("유재석 이름을 유느님으로 바꿔줘") == "유재석→유느님")
    #expect(to("인물 2는 하하야") == "인물 2→하하")
    #expect(to("인물 1은 지석진입니다.") == "인물 1→지석진")
    for t in ["인물 2는 누구야?", "인물 2 누구야", "인물 2를 흑백으로 바꿔줘", "인물 2 배경을 흑백으로 바꿔줘", "인물 3 이름을 하하로 바꿔줘", "유재석은 별로야", "인물 1을 왼쪽으로 해줘", "인물 2 나오는 장면 찾아줘"] { #expect(to(t) == nil, "\(t)") }
}

/// 실제 시상식 영상에서 나온 문제: 로고 오독과 진행자 이름이 모든 사람의 1순위 후보였습니다.
@Test func nameHintsIgnoreLogosAndTheHost() {
    typealias L = PersonLookup.ScreenLine
    let logos = ["The Ath Pingqyego Awards", "The 4th Pingquego Awards", "The Aih Pinqquego Awards", "Pingqyego Awards"]
    func frame(_ i: Int, _ speaker: String, _ line: String = "대사입니다") -> [L] {
        [L(i % 5 == 0 ? "핑계고 서상식" : "핑계고 시상식", x: 0.02, y: 0.90), L(logos[i % 4], x: 0.05, y: 0.86), L(speaker, x: 0.21, y: 0.08), L(line, x: 0.4, y: 0.09)]
    }
    let host = "유재석"
    let others = (0..<40).map { frame($0, [host, host, "지석진", "이동욱", "송은이"][$0 % 5]) }
    let two = PersonLookup.nameHints(own: (0..<12).map { frame($0, $0 % 3 == 0 ? "하하" : host) }, others: others)
    #expect(two.first == .init(name: "하하", isLikely: true))
    #expect(two.first { $0.name == host }?.isLikely != true)
    #expect(PersonLookup.nameHints(own: (0..<12).map { frame($0, $0 % 4 == 0 ? "최강창민" : host) }, others: others).first?.name == "최강창민")
    #expect(PersonLookup.nameHints(own: (0..<12).map { frame($0, $0 % 6 == 0 ? "이동욱" : host) }, others: others).first?.name == host)
    #expect(!two.contains { $0.name.contains("wards") || $0.name == "서상식" })
}

/// 화면에 이름이 내내 떠 있는 무대 영상. 잘못 읽은 "허재민"은 빠집니다.
@Test func nameHintsKeepAPersistentNameCaption() {
    typealias L = PersonLookup.ScreenLine
    let frames = (0..<10).map { [L($0 == 4 ? "2 허재민 #0606" : "2 허채민 #0606", x: 0.1, y: 0.9), L("이렇게 노래를", x: 0.3, y: 0.1)] }
    #expect(PersonLookup.nameHints(own: frames, others: []) == [.init(name: "허채민", isLikely: true)])
    #expect(PersonLookup.nameHints(own: [], others: []).isEmpty)
    #expect(PersonLookup.similar("pingqyegoawards", "pinqquegoawards") && !PersonLookup.similar("유재석", "지석진"))
    #expect(PersonLookup.query(" 인물 3 ") == nil)
    #expect(PersonLookup.query("  가수   유이 ") == "가수 유이")
}

private let entities = Data(#"""
{"entities":{
"Q1":{"labels":{"ko":{"value":"유이"}},"descriptions":{"ko":{"value":"대한민국의 배우"}},"aliases":[],"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5"}}}}],
 "P106":[{"mainsnak":{"datavalue":{"value":{"id":"Q33999"}}}}],"P27":[{"mainsnak":{"datavalue":{"value":{"id":"Q884"}}}}],"P18":[{"mainsnak":{"datavalue":{"value":"Uee 1.jpg"}}}],
 "P569":[{"mainsnak":{"datavalue":{"value":{"time":"+1988-04-09T00:00:00Z","precision":11}}}}]},"sitelinks":{"kowiki":{"title":"유이 (배우)"}}},
"Q2":{"labels":{"ko":{"value":"유이"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q202444"}}}}]}},
"Q3":{"labels":{"ko":{"value":"채시라"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5"}}}}]}},
"Q4":{"labels":{"ko":{"value":"아라가키 유이"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5"}}}}],"P569":[{"mainsnak":{}}]}},
"Q9":{"missing":""}}}
"""#.utf8)

@Test func lookupKeepsOnlyRealPeopleWithThatName() throws {
    let r = try PersonLookup.matches(entities: entities, order: ["Q3", "Q4", "Q2", "Q1", "Q9"], query: "유이")
    #expect(r.matches.map(\.id) == ["Q1", "Q4"])   // 이름이 똑같은 사람 먼저, 이름(Q2)·다른 사람(Q3) 제외
    #expect(r.labelIDs == ["Q33999", "Q884"])
    #expect(try PersonLookup.matches(entities: entities, order: ["Q3", "Q1"], query: "배우 유이").matches.map(\.id) == ["Q1"])
    #expect(try PersonLookup.matches(entities: entities, order: ["Q3", "Q1"], query: "허채민").matches.isEmpty)
    var m = try PersonLookup.naming(r.matches, labels: Data(#"{"entities":{"Q33999":{"labels":{"ko":{"value":"배우"}}}}}"#.utf8))
    m = PersonLookup.adding(extracts: Data(#"{"query":{"pages":[{"title":"유이 (배우)","extract":"유이는 배우이다."}]}}"#.utf8), to: m)
    #expect(m[0].profile.headline == "배우 · 1988년 4월 9일" && m[0].profile.nationality == "" && m[0].profile.summary == "유이는 배우이다.")
    #expect(m[0].imageFile == "Uee 1.jpg" && m[0].profile.source == "위키백과" && m[0].profile.url?.host() == "ko.wikipedia.org")
    let ids = try PersonLookup.searchIDs(wikidata: Data(#"{"search":[{"id":"Q1"},{"id":"P5"}]}"#.utf8),
        wikipedia: Data(#"{"query":{"pages":[{"index":2,"pageprops":{"wikibase_item":"Q8"}},{"index":1,"pageprops":{"wikibase_item":"Q1"}},{"index":3}]}}"#.utf8))
    #expect(ids == ["Q1", "Q8"])
    #expect(throws: (any Error).self) { try PersonLookup.searchIDs(wikidata: Data(#"{"error":{"code":"ratelimited"}}"#.utf8), wikipedia: nil) }
}

@Test func profileLinkOpensOnlyWebAddresses() {
    #expect(PersonProfile(link: "example.com/a").url?.absoluteString == "https://example.com/a")
    #expect(PersonProfile(link: "file:///etc/passwd").url == nil)
    #expect(PersonProfile(link: "메모").url == nil)
    #expect(PersonProfile(link: "  ").isEmpty)
}

@Test func profileSurvivesSavingMergingAndRescanning() throws {
    let info = PersonProfile(occupation: "가수")
    let seen = [PersonAppearanceSegment(sourcePath: "/a", sourceDuration: 100, startTime: 0, endTime: 5)]
    let a = RecognizedPerson(name: "인물 1", colorHex: "#fff", appearances: seen, centroidEmbedding: [1, 0], profile: info)
    let b = RecognizedPerson(name: "인물 2", colorHex: "#fff", appearances: seen, centroidEmbedding: [0, 1])
    #expect(PersonStoryEngine.mergePeople(sourceID: a.id, into: b.id, in: [a, b]).first?.profile == info)
    // 자동 이름이라도 정보가 있으면 다시 색인할 때 따라갑니다.
    let again = PersonIndex.keepingNames(from: [a], in: [RecognizedPerson(name: "인물 7", colorHex: "#fff", centroidEmbedding: [1, 0.01])], maxDistance: 0.2)
    #expect(again[0].profile == info && again[0].name == "인물 7")
    var archive = PersonScanVersionArchive()
    let v = archive.appendVersion(recognitionMode: .face, sensitivity: 0.24, capturePadSeconds: 0, captureMinDuration: 1, captureBoundaryMode: .fixedTime, people: [a, b])
    let saved = archive.setProfile(versionID: v.id, personID: b.id, name: "허채민", profile: PersonProfile(note: "직접"))
    let stranger = archive.setProfile(versionID: v.id, personID: UUID(), name: "x", profile: nil)
    #expect(saved && !stranger)
    let back = try PersonScanVersionArchive.decode(PersonScanVersionArchive.encode(archive))
    #expect(back.versions[0].people[1].name == "허채민" && back.versions[0].people[1].profile?.note == "직접")
    // 정보가 없던 예전 기록도 그대로 열립니다.
    let old = try JSONDecoder().decode(RecognizedPerson.self, from: Data(##"{"name":"민지","colorHex":"#fff"}"##.utf8))
    #expect(old.profile == nil)
}

@Test func subtitleCandidatesPreferSpeakerAtAppearanceAndIgnoreSoundLabels() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/video", sourceDuration: 12)])
    p.subtitleTracks = [.init(cues: [
        .init(startTime: 0, endTime: 2, text: "[박수] 안녕하세요", speaker: "유재석"),
        .init(startTime: 4, endTime: 6, text: "김민수는 왔어요", speaker: "박지민"),
        .init(startTime: 6, endTime: 7, text: "[박지민] 감사합니다"),
        .init(startTime: 8, endTime: 10, text: "Grace Hopper")
    ])]
    let names = PersonLookup.subtitleNames(in: p, spans: [.init(track: 2, start: 4.5, end: 7)])
    #expect(Array(names.prefix(2)) == ["박지민", "김민수"])
    #expect(names.contains("유재석"))
    #expect(names.contains("Grace Hopper"))
    #expect(!names.contains("박수"))
    #expect(PersonLookup.webNameHits(names, descriptions: ["박지민수", "Grace Hopper - archive", "김민수 | 소개"]) == ["김민수", "Grace Hopper"])
    #expect(PersonLookup.webNameHits(names, descriptions: ["지민", "unknown"]) == [])
}

@Test func localNameCluesHandleStageNamesAndRejectCommonNouns() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/video", sourceDuration: 12)])
    p.subtitleTracks = [.init(cues: [
        .init(startTime: 0, endTime: 2, text: "[유재석] 안녕하세요"),
        .init(startTime: 2, endTime: 5, text: "이번 주 주인공 강아지 고양이 신기한 세상"),
        .init(startTime: 5, endTime: 7, text: "아이유와 뷔, 박보검이 나와요"),
        .init(startTime: 7, endTime: 8, text: "김연아 선수가 나왔습니다")
    ])]
    let names = PersonLookup.subtitleNames(in: p, spans: [.init(track: 1, start: 2, end: 8)], localOnly: true)
    #expect(names == ["아이유", "뷔", "박보검", "김연아"])
}

@Test func portraitVotesRequireCorroborationAndSeparation() throws {
    func score(_ rows: [[Float]], linked: Int = 1) throws -> PersonLookup.PortraitScore {
        try #require(PersonLookup.portraitScore(rows: rows, linked: linked, dedicated: true))
    }
    let wrong = try score([[0.01, 0.8, 0.9]])
    #expect(PersonLookup.winner(["first": wrong], dedicated: true) == nil)
    let weak = try score([[0.1]], linked: 0)
    #expect(!weak.eligible)
    let verified = try score([[0.4, 0.45, 0.7], [0.49, 0.48, 0.46]])
    #expect(verified.votes == 2)
    #expect(PersonLookup.winner(["a": wrong, "b": verified], dedicated: true) == "b")
    let rival = try score([[0.47], [0.49]])
    #expect(PersonLookup.winner(["a": rival, "b": verified], dedicated: true) == nil)
    #expect(PersonLookup.portraitScore(rows: [[.nan]], linked: 1, dedicated: false) == nil)
}

@Test func highlightIntentAndTimelineFocus() {
    for text in ["하일라이트 영상 만들어", "하이라이트 영상 만들어줘", "인물 1 하이라이트 30초로 편집해 줘", "highlight"] {
        #expect(ChatHighlight.requested(text))
    }
    for text in ["인물 이름 찾아줘", "하이라이트 만들지 마", "자막 키워드 하이라이트 해줘", "하이라이트 만드는 방법"] {
        #expect(!ChatHighlight.requested(text))
    }
    #expect(ChatHighlight.seconds("1분 30초 하이라이트 만들어") == 90)
    var project = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 40)])
    let cards = (0..<4).map { i in
        ShotCard(id: i + 1, sourcePath: "/a", start: Double(i * 10), end: Double(i * 10 + 10), transcript: i == 3 ? "결정적 반전!" : "", quality: i == 0 ? "black" : "ok")
    }
    project.footageIndex = .init(cards: cards, visionLabel: "Test", sourceDurations: ["/a": 40])
    let ranges = ChatHighlight.ranges(project, request: "10초 하이라이트")
    #expect(ranges.contains { $0.start >= 30 })
    #expect(ranges.allSatisfy { $0.start >= 10 && $0.end <= 40 })
    #expect(abs(ranges.reduce(0) { $0 + $1.duration } - 10) < 0.01)
    let focus = ChatHighlight.ranges(project, request: "10초 하이라이트", focus: [.init(track: 1, start: 15, end: 19)])
    #expect(!focus.isEmpty && focus.allSatisfy { $0.start >= 15 && $0.end <= 19 })
}
