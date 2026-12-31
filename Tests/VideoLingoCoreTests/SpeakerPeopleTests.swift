import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct SpeakerPeopleTests {
    private let a: [Float] = [1, 0, 0], b: [Float] = [0, 1, 0], c: [Float] = [0, 0, 1]

    private func seen(_ speaker: String, _ frame: Int, _ face: [Float], lips: Double? = nil) -> SpeakerPeople.Sighting {
        .init(face: .init(speaker: speaker, frame: frame, embedding: face, quality: 0.5), lips: lips)
    }

    @Test func linksEachSpeakerToTheirOwnFace() throws {
        let sightings = (0..<5).map { seen("화자 1", $0, a, lips: 0.05) } + (5..<10).map { seen("화자 2", $0, b, lips: 0.05) } + [seen("화자 2", 10, a, lips: 0.05)]
        let found = SpeakerPeople.match(sightings, checked: ["화자 1": 6, "화자 2": 6])
        let one = try #require(found["화자 1"]), two = try #require(found["화자 2"])
        #expect(sightings[one.candidates[0].id].face.embedding == a && one.confidence == .high && one.candidates[0].isTalking)
        #expect(sightings[two.candidates[0].id].face.embedding == b && two.confidence == .high)
    }

    @Test func movingLipsDecideWhenBothAreAlwaysOnScreen() throws {
        // 두 사람이 늘 함께 나오면 얼굴만으로는 알 수 없습니다.
        func scene(_ lips: Bool) -> [SpeakerPeople.Sighting] {
            (0..<12).flatMap { n -> [SpeakerPeople.Sighting] in
                let first = n < 6, name = first ? "화자 1" : "화자 2"
                return [seen(name, n, a, lips: lips ? (first ? 0.002 : 0.05) : nil), seen(name, n, b, lips: lips ? (first ? 0.05 : 0.002) : nil)]
            }
        }
        let checked = ["화자 1": 6, "화자 2": 6]
        let blind = SpeakerPeople.match(scene(false), checked: checked)
        #expect(blind.values.allSatisfy { $0.confidence == .low })
        let shots = scene(true), found = SpeakerPeople.match(shots, checked: checked)
        #expect(shots[try #require(found["화자 1"]?.candidates.first).id].face.embedding == b)
        #expect(shots[try #require(found["화자 2"]?.candidates.first).id].face.embedding == a)
        #expect(found.values.allSatisfy { $0.confidence == .high })
    }

    @Test func stillLipsAndMixedVoicesAreNotTrusted() {
        // 듣는 사람만 비추는 장면
        let listener = (0..<4).map { seen("화자 1", $0, a, lips: 0.001) } + (4..<8).map { seen("화자 1", $0, b, lips: 0.05) }
        let found = SpeakerPeople.match(listener, checked: ["화자 1": 8])
        #expect(listener[found["화자 1"]!.candidates[0].id].face.embedding == b)
        let clear = (0..<5).map { seen("화자 1", $0, a, lips: 0.05) }
        #expect(SpeakerPeople.match(clear, checked: ["화자 1": 5])["화자 1"]?.confidence == .high)
        #expect(SpeakerPeople.match(clear, checked: ["화자 1": 5], tones: ["화자 1": VoiceTone(pitch: 180, isMixed: true)])["화자 1"]?.confidence == .low)
        let nobody = SpeakerPeople.match([], checked: ["화자 1": 5])["화자 1"]
        #expect(nobody?.confidence == SpeakerPeople.Confidence.none && nobody?.candidates.isEmpty == true)
    }

    @Test func noticesOnePersonSplitInTwo() {
        let sightings = (0..<6).map { seen("화자 1", $0, a) } + (6..<11).map { seen("화자 2", $0, a) } + [seen("화자 2", 11, c)]
        let checked = ["화자 1": 6, "화자 2": 6]
        let same = SpeakerPeople.match(sightings, checked: checked, tones: ["화자 1": VoiceTone(pitch: 120), "화자 2": VoiceTone(pitch: 125)])
        #expect(same["화자 2"]?.sameAs == "화자 1" && same["화자 1"]?.sameAs == nil && same["화자 2"]?.confidence == .low)
        // 목소리가 다르면 듣는 사람을 비춘 것입니다.
        let other = SpeakerPeople.match(sightings, checked: checked, tones: ["화자 1": VoiceTone(pitch: 120), "화자 2": VoiceTone(pitch: 230)])
        #expect(other["화자 2"]?.sameAs == nil)
    }

    @Test func doesNotOfferAPassingFaceInsteadOfTheMainOne() throws {
        // 주인공이 늘 화면에 있고, 화자 2가 말할 때 지나가는 사람이 한 번 비칩니다.
        let sightings = (0..<10).map { seen("화자 1", $0, a) } + (10..<19).map { seen("화자 2", $0, a) } + [seen("화자 2", 19, c)]
        let two = try #require(SpeakerPeople.match(sightings, checked: ["화자 1": 10, "화자 2": 10])["화자 2"])
        #expect(sightings[two.candidates[0].id].face.embedding == a && two.candidates[0].isCommon && two.confidence == .low)
    }

    @Test func bigGroupsDoNotSwallowOtherPeople() {
        // 얼굴마다 조금씩 이어지지만 양 끝은 남남입니다. 하나씩 이어 붙이면 모두 한 사람이 됩니다.
        let chain = (0..<13).map { n -> VoiceMatch.Sighting in
            let angle = Float(n) * .pi / 12
            return .init(speaker: "화자 1", frame: n, embedding: [cos(angle), sin(angle)], quality: 0.5)
        }
        let groups = VoiceMatch.groups(chain, threshold: 0.5)
        #expect(groups.count >= 2 && groups.flatMap { $0 }.sorted() == Array(0..<13))
        #expect(!groups.contains { $0.contains(0) && $0.contains(12) })
        let together = [VoiceMatch.Sighting(speaker: "화자 1", frame: 0, embedding: a, quality: 1), .init(speaker: "화자 1", frame: 0, embedding: a, quality: 1), .init(speaker: "화자 1", frame: 1, embedding: a, quality: 1)]
        #expect(VoiceMatch.groups(together, threshold: 0.5).count == 2)
    }

    private func segment(_ lines: [(String, Double, Double)]) -> TranscriptSegment {
        TranscriptSegment(jobID: UUID(), chunkIndex: 0, startTime: 0, endTime: 60, text: lines.map { "[\($0.0)] 안녕하세요." }.joined(separator: "\n"),
                          cues: lines.map { TranscriptCue(startTime: $0.1, endTime: $0.2, text: "[\($0.0)] 안녕하세요.") }, qualityNotes: [SpeakerTimeline.note])
    }

    @Test func swapsAndMergesNamesAtOnce() {
        let source = segment([("화자 1", 0, 2), ("화자 2", 3, 5), ("화자 3", 6, 8)])
        var segments = [source], translations = [TranslationSegment(transcriptID: source.id, jobID: source.jobID, targetLanguage: "ko", modelID: "m", text: source.text)]
        var timeline: SpeakerTimeline? = SpeakerTimeline(turns: (0..<3).map { SpeakerTurn(speaker: $0, start: Double($0) * 3, end: Double($0) * 3 + 2) })
        SpeakerPeople.rename(["화자 1": "화자 2", "화자 2": "화자 1", "화자 3": "민수"], segments: &segments, translations: &translations, timeline: &timeline)
        let expected = ["화자 2", "화자 1", "민수"]
        #expect(segments[0].cues?.compactMap { SpeakerLines.leadingLabel($0.text) } == expected)
        #expect(translations[0].text.split(separator: "\n").compactMap { SpeakerLines.leadingLabel(String($0)) } == expected)
        #expect((0..<3).map { timeline!.label($0) } == expected)
        SpeakerPeople.rename(["화자 1": "민수"], segments: &segments, translations: &translations, timeline: &timeline)
        #expect(SpeakerLines.labels(in: segments) == ["화자 2", "민수"])
    }

    @Test func narrowsLongLinesToWhoSpoke() {
        let source = segment([("화자 1", 0, 30), ("화자 2", 31, 33)])
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 4, end: 7), .init(speaker: 1, start: 8, end: 12), .init(speaker: 0, start: 20, end: 22)])
        let lines = SpeakerPeople.lines(in: [source], timeline: timeline)
        #expect(lines.map(\.start) == [4, 20, 31] && lines.map(\.end) == [7, 22, 33])
        #expect(lines.map(\.speaker) == ["화자 1", "화자 1", "화자 2"] && lines[0].text == "안녕하세요.")
        #expect(SpeakerPeople.lines(in: [source], timeline: nil).count == 2)
    }
}
