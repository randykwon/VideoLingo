import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct VoiceRefinementTests {
    private let timeline = SpeakerTimeline(turns: [
        .init(speaker: 0, start: 1, end: 5), .init(speaker: 1, start: 5.2, end: 9), .init(speaker: 0, start: 20, end: 24)
    ])

    private func segment(_ cues: [TranscriptCue], confidence: Double? = 0.9) -> TranscriptSegment {
        TranscriptSegment(jobID: UUID(), chunkIndex: 0, startTime: 0, endTime: 60, text: cues.map(\.text).joined(separator: "\n"),
                          language: "ko", confidence: confidence, cues: cues, qualityStatus: .good, qualityNotes: [SpeakerTimeline.note])
    }
    private func cue(_ text: String, _ start: Double, _ end: Double, words: [SpokenWord]? = nil) -> TranscriptCue {
        TranscriptCue(startTime: start, endTime: end, text: text, words: words)
    }
    private func plan(_ value: TranscriptSegment) -> [VoiceRefinement.Listen] { VoiceRefinement.plan(value, timeline: timeline, from: 0, to: 60) }

    @Test func nothingToHearAgainWhenTextMatchesTheVoices() {
        let good = segment([cue("[화자 1] 안녕하세요", 1, 5), cue("[화자 2] 반갑습니다", 5.2, 9), cue("[화자 1] 시작할까요", 20, 24)])
        #expect(plan(good).isEmpty)
        // 목소리 분석이 비었으면 아무것도 건드리지 않습니다.
        #expect(VoiceRefinement.plan(good, timeline: SpeakerTimeline(turns: []), from: 0, to: 60).isEmpty)
    }

    @Test func missedSpeechIsAddedWithItsSpeaker() throws {
        let value = segment([cue("[화자 1] 안녕하세요", 1, 5), cue("[화자 2] 반갑습니다", 5.2, 9)])
        let asked = plan(value)
        #expect(asked == [.init(reason: .missed, start: 20, end: 24)])
        let fixed = try #require(VoiceRefinement.apply([.init(cues: [cue("시작할까요", 20.1, 23.8)], confidence: 0.8)], for: asked, to: value, timeline: timeline))
        #expect(fixed.segment.cues?.map(\.text) == ["[화자 1] 안녕하세요", "[화자 2] 반갑습니다", "[화자 1] 시작할까요"] && fixed.changes == 1)
        #expect(fixed.segment.id == value.id && fixed.segment.qualityNotes?.contains(VoiceRefinement.note) == true)
        // 자신 없는 글, 옆 줄을 되풀이한 글, 듣지 못한 곳은 넣지 않습니다.
        #expect(VoiceRefinement.apply([.init(cues: [cue("시작", 20, 21)], confidence: 0.3)], for: asked, to: value, timeline: timeline) == nil)
        #expect(VoiceRefinement.apply([.init(cues: [cue("반갑습니다", 9.5, 11)], confidence: 0.9)], for: asked, to: value, timeline: timeline) == nil)
        #expect(VoiceRefinement.apply([nil], for: asked, to: value, timeline: timeline) == nil)
    }

    @Test func textWithoutAVoiceIsNeverRemoved() {
        // 음악에 묻힌 작은 말일 수 있습니다.
        #expect(plan(segment([cue("[화자 1] 안녕하세요", 1, 5), cue("[화자 2] 반갑습니다", 5.2, 9), cue("[화자 1] 시작할까요", 20, 24), cue("[화자 1] 얼마나 깊게?", 40, 41)])).isEmpty)
    }

    @Test func twoVoicesInOneLineAreSplitWhenTheWordsStayTheSame() throws {
        let rest = cue("[화자 1] 시작할까요", 20, 24)
        let value = segment([cue("[화자 1] 어디 가세요 집에 갑니다", 1, 9), rest])
        let asked = plan(value)
        #expect(asked.map(\.reason) == [.mixed(cue: 0), .mixed(cue: 0)])
        let fixed = try #require(VoiceRefinement.apply([.init(cues: [cue("어디 가세요?", 1, 4)], confidence: nil), .init(cues: [cue("집에 갑니다.", 5.2, 8)], confidence: nil)],
                                                       for: asked, to: value, timeline: timeline))
        #expect(fixed.segment.cues?.map(\.text) == ["[화자 1] 어디 가세요?", "[화자 2] 집에 갑니다.", rest.text])
        #expect(VoiceRefinement.apply([.init(cues: [cue("전혀 다른 이야기", 1, 4)], confidence: nil), .init(cues: [cue("또 다른 문장", 5.2, 8)], confidence: nil)],
                                      for: asked, to: value, timeline: timeline) == nil)
    }

    @Test func lowConfidenceAloneChangesNothing() {
        // 다시 들은 글의 신뢰도가 더 높아도 더 틀릴 때가 있어, 목소리 분석과 어긋난 곳만 다시 듣습니다.
        #expect(plan(segment([cue("[화자 1] 안녕 하세오", 1, 5), cue("[민수] 방갑습니다", 5.2, 9), cue("[화자 1] 시작 할까요", 20, 24)], confidence: 0.3)).isEmpty)
    }

    @Test func refiningFollowsTheSpeakerSwitchUnlessTurnedOff() throws {
        var options = ProcessingOptions(speakerDiarization: true)
        #expect(options.refinesByVoice)
        options.voiceRefinement = false
        #expect(!options.refinesByVoice)
        #expect(!ProcessingOptions().refinesByVoice)
        #expect(try WireCodec.decode(ProcessingOptions.self, from: WireCodec.encode(options)).voiceRefinement == false)
    }
}
