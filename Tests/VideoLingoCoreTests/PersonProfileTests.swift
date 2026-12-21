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

@Test func nameHintsPreferNamesSeenOnManyFrames() {
    let frames = [["2 허채민 #0606", "이렇게 노래를"], ["2 허채민 #0606", "박정현"], ["허채민", "하지만"], []]
    #expect(PersonLookup.nameHints(frames: frames).prefix(2) == ["허채민", "박정현"])
    #expect(PersonLookup.nameHints(frames: [["TAYLOR", "Taylor Swift live"]]) == ["Taylor Swift"])
    #expect(PersonLookup.nameHints(frames: [["이렇게", "정말로", "사랑해요"]]).isEmpty)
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
