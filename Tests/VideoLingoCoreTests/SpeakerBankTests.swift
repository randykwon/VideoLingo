import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct SpeakerBankTests {
    private func lines(_ speaker: String, _ count: Int, _ faces: [(Int, Double?)]) -> [SpeakerBank.Line] {
        (0..<count).map { _ in .init(speaker: speaker, faces: faces.map { (person: $0.0, lips: $0.1) }) }
    }

    @Test func pairsSpeakersWithTheirOwnFace() {
        // 듣는 사람이 비친 줄이 섞여 있어도 모아 보면 가려집니다.
        let found = SpeakerBank.pair(lines("화자 1", 12, [(1, 0.05), (2, 0.01)]) + lines("화자 1", 5, [(2, 0.03)]) + lines("화자 2", 10, [(2, 0.04)]))
        #expect(found == ["화자 1": 1, "화자 2": 2])
    }

    @Test func leavesDoubtfulSpeakersAlone() {
        #expect(SpeakerBank.pair(lines("화자 1", 7, [(1, 0.05)])).isEmpty, "본 줄이 적습니다")
        #expect(SpeakerBank.pair(lines("화자 1", 10, [(1, 0.03), (2, 0.03)])).isEmpty, "둘 다 말합니다")
        #expect(SpeakerBank.pair(lines("화자 1", 10, [(1, 0.001)])).isEmpty, "입이 가만있습니다")
        #expect(SpeakerBank.pair(lines("화자 1", 10, [(1, 0.05), (2, nil)])).isEmpty, "재지 못한 얼굴이 있습니다")
        // 화면 밖에서 묻는 사람의 말에 듣는 사람이 비칩니다.
        let offscreen = lines("화자 1", 6, [(1, 0.03)]) + lines("화자 1", 4, [(2, 0.03)]) + lines("화자 2", 12, [(1, 0.05)])
        #expect(SpeakerBank.pair(offscreen + lines("화자 3", 9, [(3, 0.05)])) == ["화자 2": 1, "화자 3": 3])
    }

    @Test func onePersonSplitInTwo() {
        #expect(SpeakerBank.pair(lines("화자 1", 10, [(1, 0.05)]) + lines("화자 2", 10, [(1, 0.05), (2, 0.005)])) == ["화자 1": 1, "화자 2": 1])
    }

    @Test func readsNames() {
        for (text, name) in [("화자 3은 홍길동이야", "홍길동"), ("화자3은 김응수", "김응수"), ("화자 3 이름없는사람입니다.", "이름없는사람"), ("화자 3번은 John Smith예요", "John Smith")] {
            let told = SpeakerBank.naming(text)
            #expect(told?.speaker == "화자 3" && told?.name == name, "\(text): \(told?.name ?? "-")")
        }
        for text in ["화자 3 목소리 바꿔줘", "화자 3은 누구야?", "화자 3은 누구야", "화자 3은 몰라", "이 영상 더빙해줘", "화자 3은 목소리를 남자로 바꿔줘"] { #expect(SpeakerBank.naming(text) == nil, "\(text)") }
    }

    @Test func sharesVoicesEvenly() {
        let men = (1...6).map { "화자 \($0)" }
        let voices = EditorDubbing.voices(for: men, chosen: [:], tones: Dictionary(uniqueKeysWithValues: men.map { ($0, VoiceTone(pitch: 200, tract: 1030)) }))
        #expect(Dictionary(grouping: voices.values) { $0 }.values.allSatisfy { $0.count == 2 })
    }

    @Test func excitedMenAreNotMixed() {
        let pitches = [110.0, 120, 130, 200, 210, 220]
        #expect(VoiceMatch.tone(pitches)?.isMixed == true)
        #expect(VoiceMatch.tone(pitches, tracts: [1000, 1010, 1020, 1030, 1040, 1050])?.isMixed == false)
        #expect(VoiceMatch.tone(pitches, tracts: [1000, 1010, 1020, 1190, 1200, 1210])?.isMixed == true)
    }
}
