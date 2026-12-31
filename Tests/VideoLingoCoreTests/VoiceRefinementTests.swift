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

    @Test func textWhereNobodySpokeIsRemovedOnlyWhenHeardAsSilence() throws {
        let value = segment([cue("[화자 1] 안녕하세요", 1, 5), cue("[화자 2] 반갑습니다", 5.2, 9), cue("[화자 1] 시작할까요", 20, 24), cue("[화자 1] 구독과 좋아요", 40, 43)])
        let asked = plan(value)
        #expect(asked == [.init(reason: .unheard(cue: 3), start: 40, end: 43)])
        #expect(VoiceRefinement.apply([.init(cues: [cue("구독과 좋아요", 40, 43)], confidence: 0.6)], for: asked, to: value, timeline: timeline) == nil)
        #expect(try #require(VoiceRefinement.apply([.init(cues: [], confidence: nil)], for: asked, to: value, timeline: timeline)).segment.cues?.count == 3)
        // 헛글뿐이던 구간은 무음으로 확인한 것으로 남아 다시 받아쓰지 않습니다.
        let only = segment([cue("[화자 1] 구독과 좋아요", 40, 43)]), late = SpeakerTimeline(turns: [.init(speaker: 0, start: 70, end: 75)])
        let empty = try #require(VoiceRefinement.apply([.init(cues: [], confidence: nil)], for: VoiceRefinement.plan(only, timeline: late, from: 0, to: 60), to: only, timeline: late))
        #expect(empty.segment.text.isEmpty && TranscriptCoverage.hasCompleteCheckpoint(empty.segment))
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

    @Test func unsureChunkIsReplacedOnlyByAMoreConfidentOne() throws {
        let value = segment([cue("[화자 1] 안녕 하세오", 1, 5), cue("[화자 2] 방갑습니다", 5.2, 9), cue("[화자 1] 시작 할까요", 20, 24)], confidence: 0.5)
        let asked = plan(value)
        #expect(asked == [.init(reason: .unsure, start: 1, end: 9), .init(reason: .unsure, start: 20, end: 24)])
        func heard(_ confidence: Double) -> [VoiceRefinement.Heard?] {
            [.init(cues: [cue("안녕하세요", 1, 5), cue("반갑습니다", 5.2, 9)], confidence: confidence), .init(cues: [cue("시작할까요", 20, 24)], confidence: confidence)]
        }
        let fixed = try #require(VoiceRefinement.apply(heard(0.8), for: asked, to: value, timeline: timeline))
        #expect(fixed.segment.cues?.map(\.text) == ["[화자 1] 안녕하세요", "[화자 2] 반갑습니다", "[화자 1] 시작할까요"])
        #expect(abs((fixed.segment.confidence ?? 0) - 0.8) < 0.001)
        #expect(VoiceRefinement.apply(heard(0.51), for: asked, to: value, timeline: timeline) == nil)
        #expect(VoiceRefinement.apply([heard(0.9)[0], nil], for: asked, to: value, timeline: timeline) == nil)
        // 말이 크게 줄면 신뢰도가 높아도 바꾸지 않습니다.
        #expect(VoiceRefinement.apply([.init(cues: [cue("안녕", 1, 5)], confidence: 0.9), .init(cues: [], confidence: nil)], for: asked, to: value, timeline: timeline) == nil)
        // 사용자가 화자를 고친 구간은 통째로 바꾸지 않습니다.
        let edited = segment([cue("[민수] 안녕 하세오", 1, 5), cue("[화자 2] 방갑습니다", 5.2, 9), cue("[화자 1] 시작 할까요", 20, 24)], confidence: 0.5)
        #expect(!plan(edited).contains { $0.reason == .unsure })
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
