import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct EditorSpeakersTests {
    private func cue(_ start: Double, _ speaker: String?, _ text: String = "안녕하세요.") -> EditableSubtitleCue {
        EditableSubtitleCue(startTime: start, endTime: start + 2, text: text, speaker: speaker)
    }

    private func project(_ sources: [String], _ tracks: [EditableSubtitleCue]...) -> VideoEditProject {
        VideoEditProject(clips: sources.map { VideoClipSegment(sourcePath: $0, sourceDuration: 10) },
                         subtitleTracks: tracks.map { EditableSubtitleTrack(cues: $0) })
    }

    @Test func namesEveryTrackAndMovesVoices() throws {
        let first = [cue(0, "화자 1"), cue(3, "화자 2"), cue(6, "화자 1")]
        var project = project(["/a.mp4"], first, [cue(0, nil, "[화자 1] Hello"), cue(3, nil, "[화자 2] Hi"), cue(6, nil, "[웃음] Ha")])
        project.dubbing = DubbingSettings(voices: ["화자 1": .man, "화자 2": .woman, "": .womanLow])
        project.audioTracks = [EditorDubbing.placing([.init(line: EditorDubbing.lines(first, range: nil, voices: [:])[1], file: URL(filePath: "/x.wav"), duration: 1)],
                                                     language: "ko", range: nil, in: project).audioTracks[0]]
        let speakers = EditorSpeakers(project)
        #expect(speakers.speakers.map(\.id) == ["화자 1", "화자 2"] && speakers.speakers.map(\.lines) == [2, 1])
        // 이름을 서로 맞바꿔도 섞이지 않습니다.
        let next = speakers.applying(names: ["화자 1": "화자 2", "화자 2": " [지수] "], voices: ["화자 1": .man, "화자 2": .womanBright],
                                     tones: ["화자 1": VoiceTone(pitch: 120)], to: project)
        #expect(next.subtitleTracks[0].cues.map(\.speaker) == ["화자 2", "지수", "화자 2"])
        #expect(next.subtitleTracks[1].cues.map(\.text) == ["[화자 2] Hello", "[지수] Hi", "[웃음] Ha"])
        #expect(EditorSpeakers(next).speakers.map(\.id) == ["화자 2", "지수"])
        #expect(next.dubbing?.voices == ["화자 2": .man, "지수": .womanBright, "": .womanLow])
        #expect(next.dubbing?.tones == ["화자 2": VoiceTone(pitch: 120)])
        #expect(next.audioTracks[0].dub?.speaker == "지수")
        #expect(speakers.applying(names: ["화자 1": "지수"], to: project).dubbing?.voices == ["지수": .man, "화자 2": .woman, "": .womanLow])
        #expect(speakers.applying(names: [:], voices: [:], to: project).dubbing?.voices == ["": .womanLow])
        #expect(next.subtitleTracks[0].cues.map(\.startTime) == [0, 3, 6] && next.clips == project.clips)
    }

    @Test func sameNumberInTwoVideosIsTwoPeople() throws {
        let project = project(["/one/a.mp4", "/two/a.mp4"], [cue(0, "화자 1"), cue(3, "화자 2"), cue(6, "지수"), cue(11, "화자 1"), cue(14, "지수")])
        let speakers = EditorSpeakers(project)
        #expect(speakers.speakers.map(\.id).sorted() == ["지수", "화자 1 · a.mp4", "화자 1 · a.mp4 (2)", "화자 2"].sorted())
        #expect(speakers.lines.map(\.speaker) == ["화자 1 · a.mp4", "화자 2", "지수", "화자 1 · a.mp4 (2)", "지수"])
        let named = speakers.applying(names: ["화자 1 · a.mp4 (2)": "민호"], to: project)
        #expect(named.subtitleTracks[0].cues.map(\.speaker) == ["화자 1", "화자 2", "지수", "민호", "지수"])
        let voices = speakers.applying(names: [:], voices: ["화자 1 · a.mp4": .man, "화자 1 · a.mp4 (2)": .woman], to: project)
        #expect(voices.subtitleTracks[0].cues.map(\.speaker) == ["화자 1", "화자 2", "지수", "화자 3", "지수"])
        #expect(voices.dubbing?.voices["화자 1"] == .man && voices.dubbing?.voices["화자 3"] == .woman)
    }

    @Test func mergingKeepsTheVoiceOfTheBusierSpeaker() {
        let project = project(["/a.mp4"], [cue(0, "화자 1"), cue(3, "화자 2"), cue(6, "화자 2")])
        let next = EditorSpeakers(project).applying(names: ["화자 1": "지수", "화자 2": "지수"], voices: ["화자 1": .man, "화자 2": .woman], to: project)
        #expect(next.dubbing?.voices == ["지수": .woman] && Set(next.subtitleTracks[0].cues.map(\.speaker)) == ["지수"])
        #expect(EditorSpeakers(VideoEditProject()).speakers.isEmpty)
        #expect(EditorSpeakers(project).applying(names: [:], to: project) == project)
    }

    @Test func findsTheScannedPersonOnlyWhenClear() {
        func person(_ name: String, _ face: [Float], _ kind: PersonRecognitionKind = .face) -> RecognizedPerson {
            RecognizedPerson(name: name, colorHex: "#000000", recognitionKind: kind, centroidEmbedding: face)
        }
        let people = [person("하늘", [1, 0, 0]), person("바다", [0, 1, 0]), person("목소리", [0, 0, 1], .voice)]
        #expect(EditorSpeakers.person(like: [[0.9, 0.1, 0]], backend: "CoreML", among: people)?.name == "하늘")
        #expect(EditorSpeakers.person(like: [[1, 1, 0]], backend: "CoreML", among: people) == nil)
        #expect(EditorSpeakers.person(like: [[0, 0, 1]], backend: "CoreML", among: people) == nil)
        #expect(EditorSpeakers.person(like: [], backend: "CoreML", among: people) == nil)
    }

    @Test func mergingLeavesOtherSpeakersAlone() {
        func cue(_ t: Double, _ who: String) -> EditableSubtitleCue { .init(startTime: t, endTime: t + 1, text: "말", speaker: who) }
        let clips = ["/a.mp4", "/b.mp4"].map { VideoClipSegment(sourcePath: $0, sourceDuration: 10) }
        // ‘화자 1’은 두 영상에 있지만 합치지 않으므로 이름이 바뀌면 안 됩니다.
        let cues = [cue(0, "화자 1"), cue(2, "화자 2"), cue(4, "화자 3"), cue(6, "화자 3"), cue(12, "화자 1")]
        var project = VideoEditProject(clips: clips, subtitleTracks: [EditableSubtitleTrack(cues: cues), EditableSubtitleTrack(cues: cues)])
        project.dubbing = DubbingSettings()
        project.dubbing?.voices = ["화자 1": .man, "화자 3": .womanLow]
        project.dubbing?.tones = ["화자 1": VoiceTone(pitch: 110), "화자 3": VoiceTone(pitch: 210)]
        let next = EditorSpeakers(project).merging(["화자 2", "화자 3"], into: "화자 2", in: project)
        for track in next.subtitleTracks { #expect(track.cues.map(\.speaker) == ["화자 1", "화자 2", "화자 2", "화자 2", "화자 1"]) }
        #expect(next.dubbing?.voices == ["화자 1": .man, "화자 2": .womanLow])
        #expect(next.dubbing?.tones == ["화자 1": VoiceTone(pitch: 110), "화자 2": VoiceTone(pitch: 210)])
    }
}
