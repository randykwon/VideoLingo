import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct CastEngineTests {
    /// 사람마다 다른 방향의 특징에 줄마다 조금씩 다른 흔들림을 더합니다.
    private func voice(_ person: Int, _ seed: Int, noise: Float = 0.25) -> [Float] {
        var state = UInt64(seed &* 7919 &+ 13)
        return (0..<24).map { i in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (i % 6 == person ? 1 : 0) + noise * (Float(state >> 40) / Float(1 << 24) * 2 - 1)
        }
    }
    private func line(_ i: Int, _ person: Int, label: String?, length: Double = 3) -> CastEngine.Line {
        .init(start: Double(i) * 4, end: Double(i) * 4 + length, text: "대사 \(i)", label: label, voice: voice(person, i))
    }

    @Test func surplusSpeakerGoesBackToTheRealPeople() throws {
        // 세 사람인데 받아쓰기가 넷으로 나눴고, 넷째에는 두 사람의 말이 섞여 있습니다.
        let who = (0..<60).map { [0, 1, 1, 2, 1][$0 % 5] }
        let lines = who.enumerated().map { i, p in line(i, p, label: i % 13 == 0 ? "화자 4" : "화자 \(p + 1)") }
        for count in [3, nil] as [Int?] {
            let result = try #require(CastEngine.match(lines, count: count))
            #expect(result.count == 3 && Set(result.labels) == ["화자 1", "화자 2", "화자 3"])
            #expect(lines.indices.allSatisfy { result.label($0) == "화자 \(who[$0] + 1)" })
        }
    }

    @Test func wrongLabelsFollowTheVoiceAndNamesStay() throws {
        let who = (0..<40).map { $0 % 2 }
        let lines = who.enumerated().map { i, p in line(i, p, label: i == 7 ? "지수" : p == 0 ? "지수" : "화자 2") }
        let result = try #require(CastEngine.match(lines, count: 2))
        #expect(result.label(7) == "화자 2" && result.label(6) == "지수" && Set(result.labels) == ["지수", "화자 2"])
    }

    @Test func lipsDecideWhenEveryoneIsAlwaysOnScreen() throws {
        let who = (0..<45).map { $0 % 3 }
        var lines = who.enumerated().map { i, p in line(i, p, label: nil) }
        // 이 줄의 목소리는 둘 가운데 누구인지 알 수 없습니다.
        lines[44].voice = zip(voice(0, 44, noise: 0), voice(2, 44, noise: 0)).map(+)
        let faces = who.enumerated().flatMap { i, p in
            (0..<3).map { f in CastEngine.Face(line: i, embedding: (0..<8).map { $0 == f ? 1 : 0.05 }, quality: 0.5, lips: f == p ? 0.05 : 0.004) }
        }
        let voiceOnly = try #require(CastEngine.match(lines, count: 3))
        #expect(!voiceOnly.isSure(44))
        let result = try #require(CastEngine.match(lines, faces: faces, count: 3))
        #expect(result.isSure(44) && result.person(44) == result.person(2) && result.person(44) != result.person(0))
        #expect(result.faces.allSatisfy { $0?.confidence == .high })
        for p in 0..<3 { #expect(faces[try #require(result.faces[result.person(p)]).faces[0]].embedding[p] == 1) }
    }

    @Test func onlyUnclearLinesAreAskedAndOnlyGoodAnswersCount() throws {
        var lines = (0..<30).map { line($0, $0 % 2, label: nil) }
        lines[10].voice = []
        lines[21].voice = []
        var result = try #require(CastEngine.match(lines, count: 2))
        #expect(Set(result.unsure) == [10, 21])
        let question = try #require(CastEngine.questions(lines, result).first)
        #expect(question.lines == [10, 21] && question.prompt.contains("#10 (?): 대사 10") && question.prompt.contains("...") && !question.prompt.contains("대사 0\n"))
        let before = result
        #expect(CastEngine.apply("모르겠습니다", to: question, &result) == 0 && result.chances == before.chances)
        let sure = CastEngine.letter(1 - result.person(12))
        CastEngine.apply(#"{"answers":[{"line":10,"speaker":"B","sure":true},{"line":21,"speaker":"A","sure":false},{"line":12,"speaker":"\#(sure)","sure":true},{"line":99,"speaker":"A","sure":true}]}"#, to: question, &result)
        #expect(result.person(10) == 1 && result.chances[21] == before.chances[21] && result.chances[12] == before.chances[12])
    }

    @Test func nothingHeardMeansNoGuess() {
        #expect(CastEngine.match([.init(start: 0, end: 2, text: "안녕", label: "화자 1")], count: 2) == nil)
        #expect(CastEngine.match([], count: 3) == nil)
    }

    @Test func assigningKeepsTextTimesAndTranslationsTogether() {
        let job = UUID()
        func segment(_ n: Int, _ labels: [String]) -> TranscriptSegment {
            TranscriptSegment(jobID: job, chunkIndex: n, startTime: Double(n) * 10, endTime: Double(n) * 10 + 9, text: "", language: "ko",
                              cues: labels.enumerated().map { TranscriptCue(startTime: Double(n) * 10 + Double($0) * 3, endTime: Double(n) * 10 + Double($0) * 3 + 2, text: "[\($1)] 말 \($0)") }, qualityNotes: [SpeakerTimeline.note])
        }
        let original = [segment(0, ["화자 1", "화자 4", "지수"]), segment(1, ["화자 1", "지수"])]
        var segments = original
        var translations = [TranslationSegment(transcriptID: segments[0].id, jobID: job, targetLanguage: "en", modelID: "m", text: "[화자 1] a\n[화자 4] b\n[지수] c")]
        var timeline: SpeakerTimeline? = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 3, end: 5), .init(speaker: 2, start: 6, end: 8),
                                                                .init(speaker: 0, start: 10, end: 12), .init(speaker: 2, start: 13, end: 15), .init(speaker: 0, start: 30, end: 33)], names: ["화자 3": "지수"])
        let cues = CastEngine.cues(in: segments)
        #expect(cues.map(\.label) == ["화자 1", "화자 4", "지수", "화자 1", "지수"] && cues[1].text == "말 1")
        CastEngine.assign([cues[0].key: "지수", cues[1].key: "지수"], segments: &segments, translations: &translations, timeline: &timeline)
        #expect(CastEngine.cues(in: segments).map(\.label) == ["지수", "지수", "지수", "화자 1", "지수"])
        #expect(segments[1] == original[1] && segments[0].cues?.map(\.startTime) == original[0].cues?.map(\.startTime))
        #expect(translations[0].text == "[지수] a\n[지수] b\n[지수] c")
        // 아직 받아쓰지 않은 30초의 화자는 그대로이고, 다시 붙여도 고친 화자가 나옵니다.
        #expect(timeline.map { t in t.turns.map { t.label($0.speaker) } } == ["지수", "지수", "지수", "화자 1", "지수", "화자 1"])
    }

    @Test func editorTracksFollowEachLine() throws {
        func cue(_ t: Double, _ who: String) -> EditableSubtitleCue { .init(startTime: t, endTime: t + 2, text: "말", speaker: who) }
        let main = EditableSubtitleTrack(cues: [cue(0, "화자 1"), cue(3, "화자 4"), cue(6, "화자 2")]), other = EditableSubtitleTrack(cues: [cue(0.1, "화자 1"), cue(3.1, "화자 4"), cue(6.1, "화자 2")])
        var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 20)], subtitleTracks: [main, other])
        project.dubbing = DubbingSettings()
        project.dubbing?.voices = ["화자 1": .manLow]
        let speakers = EditorSpeakers(project, preferring: main)
        let next = speakers.assigning([main.cues[0].id: "화자 1", main.cues[1].id: "화자 1", main.cues[2].id: "화자 2"], in: project)
        #expect(next.subtitleTracks.allSatisfy { $0.cues.map(\.speaker) == ["화자 1", "화자 1", "화자 2"] } && next.dubbing?.voices == ["화자 1": .manLow])
    }

    @Test func onePersonInTwoVideosStaysOnePerson() throws {
        func cue(_ t: Double, _ who: String) -> EditableSubtitleCue { .init(startTime: t, endTime: t + 2, text: "말", speaker: who) }
        let track = EditableSubtitleTrack(cues: [cue(1, "화자 1"), cue(4, "화자 2"), cue(11, "화자 1"), cue(14, "화자 2")])
        let project = VideoEditProject(clips: ["/a.mp4", "/b.mp4"].map { VideoClipSegment(sourcePath: $0, sourceDuration: 10) }, subtitleTracks: [track])
        let speakers = EditorSpeakers(project), ids = speakers.cues.map { $0.line.speaker! }
        #expect(Set(ids).count == 4)
        // 첫 영상의 화자 1과 둘째 영상의 화자 2가 같은 사람입니다.
        let next = speakers.assigning(Dictionary(uniqueKeysWithValues: zip(track.cues.map(\.id), [ids[0], ids[1], ids[2], ids[0]])), avoiding: ["인물 1"], in: project)
        let names = next.subtitleTracks[0].cues.map(\.speaker!)
        #expect(names[0] == "인물 2" && names[3] == "인물 2" && Set(names).count == 3)
        #expect(EditorSpeakers(next).speakers.count == 3)
    }
}
