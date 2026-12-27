import Foundation
import Testing
@testable import VideoLingoCore

private let model = "CoreML (T)"
/// 코사인 거리가 d인 단위 벡터. `axis`가 다르면 서로 거의 다른 사람입니다.
private func vector(_ d: Float, axis: Int = 0) -> [Float] {
    var v = [Float](repeating: 0, count: 8)
    v[axis] = 1 - d
    v[7] = (1 - (1 - d) * (1 - d)).squareRoot()
    return v
}
private func face(_ v: [Float], quality: Double = 0.5, backend: String = model) -> FaceBank.Face { .init(backend: backend, quality: quality, embedding: v) }

@Test func faceBankRecognizesKnownPeopleOnly() {
    let a = UUID(), b = UUID()
    var bank = FaceBank()
    bank.add([face(vector(0))], to: a, name: "하하")
    bank.add([face(vector(0, axis: 1))], to: b)
    #expect(bank.match([vector(0.2)], backend: model) == .person(a, distance: bank.people[0].faces[0].embedding == vector(0) ? PersonStoryEngine.cosineDistance(vector(0.2), vector(0)) : -1))
    #expect(bank.match([vector(0, axis: 2)], backend: model) == .none)
    #expect(bank.match([vector(0)], backend: "다른 모델") == .none)
    #expect(bank.match([], backend: model) == .none)
    // 두 사람과 똑같이 닮으면 고르지 않습니다.
    var middle = [Float](repeating: 0, count: 8)
    middle[0] = 1; middle[1] = 1
    #expect(bank.match([middle], backend: model) == .unsure)
    #expect(bank.destination(for: [middle], backend: model, asked: false) == .skip)
    #expect(bank.destination(for: [middle], backend: model, asked: true) == .new)
}

@Test func faceBankNeverMixesDifferentNames() {
    let a = UUID()
    var bank = FaceBank()
    bank.add([face(vector(0))], to: a, name: "하하")
    #expect(bank.destination(for: [vector(0.1)], backend: model, name: "인물 2", asked: false) == .existing(a))
    #expect(bank.destination(for: [vector(0.1)], backend: model, name: "하하", asked: false) == .existing(a))
    #expect(bank.destination(for: [vector(0.1)], backend: model, name: "정준하", asked: false) == .skip)
    #expect(bank.destination(for: [vector(0.1)], backend: model, name: "정준하", asked: true) == .new)
    // 같은 이름이면 조금 덜 닮아도 같은 사람이고, 전혀 다르면 동명이인입니다.
    #expect(bank.destination(for: [vector(0.55)], backend: model, name: "하하", asked: false) == .existing(a))
    #expect(bank.destination(for: [vector(0.55)], backend: model, asked: false) == .new)
    #expect(bank.destination(for: [vector(0, axis: 3)], backend: model, name: "하하", asked: false) == .new)
}

@Test func faceBankKeepsVariedFacesWithinTheLimit() {
    let id = UUID()
    var bank = FaceBank()
    let first = face(vector(0), quality: 0.4), better = face(vector(0.001), quality: 0.9)
    #expect(bank.add([first], to: id, name: "인물 1") == [first.id])
    #expect(bank.people[0].name.isEmpty)
    #expect(bank.add([better], to: id, name: "하하", videos: ["/a.mp4", "/a.mp4"]) == [better.id])
    #expect(bank.people[0].faces.map(\.id) == [better.id] && bank.people[0].videos == ["/a.mp4"] && bank.people[0].name == "하하")
    bank.add((1...7).flatMap { n in [face(vector(0, axis: n % 7)), face(vector(0.3, axis: n % 7)), face(vector(0.6, axis: n % 7))] }, to: id)
    #expect(bank.people[0].faces.count == FaceBank.maxFaces)
    bank.add([face(vector(0))], to: id, name: "다른 이름")
    #expect(bank.people[0].name == "하하" && bank.people.count == 1)
}

@Test func faceBankMergesRenamesAndRemoves() {
    let a = UUID(), b = UUID(), c = UUID(), now = Date(timeIntervalSince1970: 100)
    var bank = FaceBank()
    bank.add([face(vector(0))], to: a, videos: ["/1"], now: now)
    bank.add([face(vector(0.45))], to: b, name: "하하", profile: PersonProfile(occupation: "가수"), videos: ["/2"], now: now + 1)
    bank.add([face(vector(0, axis: 2))], to: c, now: now + 2)
    #expect(bank.similar(to: a, backend: model).map(\.id) == [b])
    #expect(bank.sorted().map(\.id) == [b, c, a])
    #expect(bank.sorted(matching: "가수").map(\.id) == [b])
    #expect(bank.merge([a]) == nil)
    #expect(bank.merge([a, b]) == b)
    #expect(bank.people.map(\.id) == [b, c] && bank[b]?.faces.count == 2 && Set(bank[b]!.videos) == ["/1", "/2"])
    bank.rename(b, to: "  유재석 ")
    #expect(bank[b]?.name == "유재석")
    bank.removeFace(bank[b]!.faces[0].id, from: b)
    bank.removeFace(bank[b]!.faces[0].id, from: b)
    #expect(bank[b]?.faces.count == 1)
}

@Test func faceBankSurvivesSavingAndOldScansStillOpen() throws {
    var bank = FaceBank()
    bank.add([face(vector(0.3), quality: 0.7)], to: UUID(), name: "하하", profile: PersonProfile(note: "메모"), videos: ["/a.mp4"], now: Date(timeIntervalSince1970: 5))
    #expect(try JSONDecoder().decode(FaceBank.self, from: JSONEncoder().encode(bank)) == bank)
    var person = RecognizedPerson(name: "하하", colorHex: "#FFFFFF")
    let old = try JSONDecoder().decode(RecognizedPerson.self, from: JSONEncoder().encode(person))
    #expect(old.bankID == nil)
    person.bankID = UUID()
    #expect(try JSONDecoder().decode(RecognizedPerson.self, from: JSONEncoder().encode(person)).bankID == person.bankID)
}
