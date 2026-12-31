import Foundation
import Testing
@testable import VideoLingoCore

private func angle(_ degrees: Double) -> [Float] { [Float(cos(degrees * .pi / 180)), Float(sin(degrees * .pi / 180))] }

@Test func faceMergeAsksOnlyNearFacesThatNeverAppearTogether() {
    let centers = [angle(0), angle(40), angle(50), angle(170)]
    let pairs = FaceMerge.pairs(centers, within: 0.5) { ($0, $1) == (1, 2) }
    #expect(pairs.map { [$0.a, $0.b] } == [[0, 1], [0, 2]])
}

@Test func faceMergeNeverJoinsThroughAThirdFace() {
    let pairs: [FaceMerge.Pair] = [.init(a: 0, b: 1, distance: 0.1), .init(a: 1, b: 2, distance: 0.2), .init(a: 0, b: 2, distance: 0.3)]
    #expect(FaceMerge.merged(3, pairs: pairs, answers: [true, true, nil]) { _, _ in false } == [[0, 1, 2]])
    #expect(FaceMerge.merged(3, pairs: pairs, answers: [true, true, false]) { _, _ in false } == [[0, 1], [2]])
    #expect(FaceMerge.merged(3, pairs: pairs, answers: [true, true, nil]) { ($0, $1) == (0, 2) || ($0, $1) == (2, 0) } == [[0, 1], [2]])
    #expect(FaceMerge.merged(3, pairs: pairs, answers: [nil, nil, nil]) { _, _ in false } == [[0], [1], [2]])
}

@Test func faceMergeReadsAnswers() {
    #expect(FaceMerge.answer("```json\n{\"same\": true}\n```") == true)
    #expect(FaceMerge.answer("{\"same\":false}") == false)
    #expect(FaceMerge.answer("yes") == nil)
}

@Test func faceMergeKeepsNamedPeopleApart() {
    func person(_ name: String, _ seconds: Double) -> RecognizedPerson {
        RecognizedPerson(name: name, colorHex: "#000000", appearances: [.init(sourcePath: "/a", sourceDuration: 100, startTime: 0, endTime: seconds, averageFaceFocusX: 0.5, peakQuality: 1, sampleCount: 1)])
    }
    let people = [person("인물 1", 50), person("민수", 5), person("영희", 9), person("인물 4", 1)]
    let joins = FaceMerge.joins(people, groups: [[0, 1], [2], [3]])
    #expect(joins == [.init(source: people[0].id, target: people[1].id)])
    #expect(FaceMerge.apply(joins, to: people).map(\.name) == ["민수", "영희", "인물 4"])
    #expect(FaceMerge.joins(people, groups: [[1, 2]]).isEmpty)
}

@Test func faceMergeExamUsesKnownAnswers() {
    var faces: [CastEngine.Face] = []
    for line in 0..<8 { for person in 0..<2 { faces.append(.init(line: line, embedding: angle(Double(person) * 80 + Double(line) * 2), quality: 1, lips: nil)) } }
    let groups = CastEngine.faceGroups(faces, threshold: 0.3), exam = FaceMerge.exam(faces, groups: groups, each: 6)
    #expect(groups.count == 2)
    #expect(exam.count(where: \.same) == 6 && exam.count { !$0.same } == 6)
    #expect(exam.allSatisfy { ($0.a % 2 == $0.b % 2) == $0.same })
}

@Test func faceMergeUsesGemmaOnlyWhenChosen() {
    #expect(VisionModel.order(preferring: nil) == [.qwen])
    #expect(VisionModel.order(preferring: .qwen) == [.qwen])
    #expect(VisionModel.order(preferring: .gemma) == [.gemma, .qwen])
}
