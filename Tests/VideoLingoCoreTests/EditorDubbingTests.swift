import Foundation
import Testing
@testable import VideoLingoCore

struct EditorDubbingTests {
    private func cue(_ start: Double, _ end: Double, _ text: String, _ speaker: String? = nil) -> EditableSubtitleCue {
        EditableSubtitleCue(startTime: start, endTime: end, text: text, speaker: speaker)
    }
    private func project(_ cues: [EditableSubtitleCue]) -> VideoEditProject {
        VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 60)], subtitleTracks: [EditableSubtitleTrack(cues: cues)])
    }
    private func made(_ lines: [EditorDubbing.Line], _ duration: Double = 2) -> [EditorDubbing.Made] {
        lines.map { .init(line: $0, file: URL(filePath: "/speech/\($0.text).wav"), duration: duration) }
    }
    private let cues = [(0.0, "화자 1", "하나"), (10, "화자 2", "둘"), (20, "화자 1", "셋"), (30, "화자 2", "넷")]

    @Test func speakersAndSoundNotes() {
        let list = [cue(0, 2, "[화자 2] 안녕\n하세요"), cue(3, 5, "[웃음]"), cue(6, 8, "반가워요 [박수]", "화자 1"), cue(9, 10, "혼잣말")]
        #expect(EditorDubbing.speakers(in: list).map(\.lines) == [1, 1, 1])
        #expect(Set(EditorDubbing.speakers(in: list).map(\.name)) == ["화자 1", "화자 2", ""])
        #expect(EditorDubbing.lines(list, range: nil, voices: ["화자 2": .manLow]).map(\.text) == ["안녕 하세요", "반가워요", "혼잣말"])
        #expect(EditorDubbing.lines(list, range: nil, voices: ["화자 2": .manLow]).first?.voice == .manLow)
    }

    @Test func everySpeakerGetsAnotherVoice() {
        let speakers = (1...6).map { "화자 \($0)" }
        let voices = EditorDubbing.voices(for: speakers, chosen: ["화자 3": .woman, "떠난 사람": .man])
        #expect(Set(voices.values).count == 6 && voices["화자 3"] == .woman && voices.count == 6)
        #expect(EditorDubbing.voices(for: speakers + ["화자 7"], chosen: [:]).count == 7)
    }

    @Test func voicesFollowTheOriginalSpeaker() {
        let tones = ["화자 1": VoiceTone(pitch: 110), "화자 2": VoiceTone(pitch: 230), "화자 3": VoiceTone(pitch: 152), "화자 4": VoiceTone(pitch: 95)]
        let speakers = (1...5).map { "화자 \($0)" }
        let voices = EditorDubbing.voices(for: speakers, chosen: [:], tones: tones)
        #expect(voices["화자 1"]?.base == .man && voices["화자 3"]?.base == .man && voices["화자 4"]?.base == .man && voices["화자 2"] == .woman)
        #expect(Set(voices.values).count == 5, "듣지 못한 화자도 남은 목소리를 받습니다")
        #expect(EditorDubbing.voices(for: speakers, chosen: ["화자 1": .womanLow], tones: tones)["화자 1"] == .womanLow, "직접 고른 목소리가 먼저입니다")
        let men = (1...5).map { "남자 \($0)" }
        let crowd = EditorDubbing.voices(for: men, chosen: [:], tones: Dictionary(uniqueKeysWithValues: men.map { ($0, VoiceTone(pitch: 120)) }))
        #expect(crowd.count == 5 && crowd.values.allSatisfy { $0.base == .man }, "목소리가 모자라도 남자는 남자 목소리입니다")
    }

    @Test func oldDubbingSettingsStillOpen() throws {
        let old = Data(#"{"voices":{"화자 1":"woman"},"originalVolume":0.3}"#.utf8)
        let read = try JSONDecoder().decode(DubbingSettings.self, from: old)
        #expect(read.voices == ["화자 1": .woman] && read.tones == nil)
    }

    @Test func rangeTakesOnlyCuesMostlyInside() {
        let list = [cue(0, 4, "앞"), cue(4, 8, "걸침"), cue(9, 11, "안"), cue(19, 25, "뒤")]
        #expect(EditorDubbing.lines(list, range: 5..<20, voices: [:]).map(\.text) == ["걸침", "안"])
    }

    @Test func rangeReplacesOnlyItsOwnDubbing() {
        let list = cues.map { cue($0.0, $0.0 + 3, $0.2, $0.1) }
        var base = project(list)
        base.audioTracks = [AudioBGMTrack(sourcePath: "/music.m4a", sourceDuration: 60, isLooping: false)]
        let all = EditorDubbing.placing(made(EditorDubbing.lines(list, range: nil, voices: [:])), language: "ko", range: nil, in: base)
        #expect(all.audioLanes.count == 3)
        #expect(Set(all.audioLanes.dropFirst().map { $0.items.map { $0.dub?.text } }) == [["하나", "셋"], ["둘", "넷"]])
        let range = 8.0..<24.0
        let again = EditorDubbing.placing(made(EditorDubbing.lines(list, range: range, voices: ["화자 1": .manLow]), 16), language: "ko", range: range, in: all)
        let old = Dictionary(uniqueKeysWithValues: all.audioTracks.map { ($0.dub?.text ?? "음악", $0) })
        let new = Dictionary(uniqueKeysWithValues: again.audioTracks.map { ($0.dub?.text ?? "음악", $0) })
        #expect(new["하나"] == old["하나"] && new["넷"] == old["넷"] && new["음악"] == old["음악"])
        #expect(new["셋"]?.dub?.voice == .manLow && new["둘"]?.id != old["둘"]?.id)
        // 길어도 구간 밖의 더빙을 침범하지 않습니다.
        #expect(again.audioTracks.filter { $0.dub != nil }.allSatisfy { $0.dub?.text == "넷" || $0.timelineEnd <= 30.001 })
        #expect(again.audioLanes.count == 3)
        // 앞줄이 구간을 다 채우면 뒷줄은 빠지고, 그래도 구간 밖은 그대로입니다.
        let full = EditorDubbing.placing(made(EditorDubbing.lines(list, range: range, voices: [:]), 40), language: "ko", range: range, in: all)
        #expect(full.audioTracks.compactMap { $0.dub?.text }.sorted() == ["넷", "둘", "하나"])
        #expect(full.audioTracks.first { $0.dub?.text == "넷" } == old["넷"])
        let none = EditorDubbing.placing([], language: "", range: nil, in: again)
        #expect(none.audioTracks.map(\.sourcePath) == ["/music.m4a"])
    }

    @Test func originalSoundDipsOnlyUnderDubbing() {
        let list = [cue(10, 12, "가"), cue(12.5, 14, "나"), cue(30, 32, "다")]
        var project = EditorDubbing.placing(made(EditorDubbing.lines(list, range: nil, voices: [:])), language: "ko", range: nil, in: project(list))
        let quiet = EditorDubbing.quietRanges(in: project)
        #expect(quiet.count == 2 && quiet[0].lowerBound == 10)
        for (time, gain) in [(0.0, 1.0), (9.5, 1), (10, 0.2), (12.2, 0.2), (20, 1), (31, 0.2), (59, 1)] {
            #expect(abs(EditorDubbing.gain(at: time, quiet: quiet, level: 0.2) - gain) < 0.001, "\(time)")
        }
        #expect(abs(EditorDubbing.gain(at: 9.94, quiet: quiet, level: 0.2) - 0.6) < 0.001)
        for i in project.audioTracks.indices { project.audioTracks[i].isMuted = true }
        #expect(EditorDubbing.quietRanges(in: project).isEmpty)
    }

    @Test func originalStaysQuietUntilItsOwnLineEnds() {
        // 더빙은 1초인데 원래 말은 4초입니다.
        let list = [cue(10, 14, "가")]
        var project = EditorDubbing.placing(made(EditorDubbing.lines(list, range: nil, voices: [:]), 1), language: "ko", range: nil, in: project(list))
        #expect(EditorDubbing.quietRanges(in: project) == [10..<14])
        // 컷 편집은 자막에 새 ID를 줍니다.
        project.subtitleTracks[0].cues[0].id = UUID()
        #expect(EditorDubbing.quietRanges(in: project) == [10..<14])
        project.subtitleTracks = []
        #expect(EditorDubbing.quietRanges(in: project) == [10..<11])
    }

    @Test func savedProjectsKeepDubbingAndOldOnesStillOpen() throws {
        let list = cues.map { cue($0.0, $0.0 + 3, $0.2, $0.1) }
        var project = EditorDubbing.placing(made(EditorDubbing.lines(list, range: nil, voices: [:])), language: "ko", range: nil, in: project(list))
        project.dubbing = DubbingSettings(voices: ["화자 1": .womanLow], originalVolume: 0.3)
        let back = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(project))
        #expect(back.audioTracks == project.audioTracks && back.dubbing == project.dubbing)
        var old = self.project(list)
        old.dubbingTrack = AudioDubbingTrack(segments: [DubbingSegment(audioPath: "/x.m4a", timelineStart: 3, duration: 2, text: "옛것")])
        let split = EditorDubbing.splitting(old)
        #expect(split.dubbingTrack == nil && split.audioTracks.first?.dub?.text == "옛것" && split.audioTracks.first?.timelineStart == 3)
    }

    @Test func readsTheChosenLanguage() throws {
        let spoken = EditableSubtitleTrack(name: "클립 STT 원문 자막", language: "auto", cues: [cue(1, 3, "[화자 1] こんにちは、今日はとても良い天気ですね。")])
        let translated = EditableSubtitleTrack(name: "KO 번역 자막", language: "ko", cues: [cue(1, 3, "안녕하세요.")])
        let paired = EditableSubtitleTrack(name: "내 자막", language: "ja", cues: [cue(1, 3, "こんにちは。")])
        var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/v.mp4", sourceDuration: 60)], subtitleTracks: [spoken, translated, paired])
        // 원어 자막을 눌러 둔 채여도 번역을 읽습니다.
        #expect(EditorDubbing.track(in: project, selected: spoken.id)?.id == translated.id)
        project.dubbing = DubbingSettings(voices: ["화자 1": .man], originalVolume: 0)
        project.dubbing?.reading = .original
        #expect(EditorDubbing.tracks(.original, in: project).map(\.id) == [spoken.id, paired.id])
        #expect(EditorDubbing.track(in: project, selected: translated.id)?.id == spoken.id && EditorDubbing.language(of: spoken) == "ja")
        project.dubbing?.trackID = paired.id
        #expect(EditorDubbing.track(in: project, selected: spoken.id)?.id == paired.id)
        let back = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(project))
        #expect(back.dubbing == project.dubbing)
        let old = try JSONDecoder().decode(DubbingSettings.self, from: Data(#"{"voices":{},"originalVolume":0}"#.utf8))
        #expect(old.reading == nil && old.trackID == nil)
        // 한쪽만 있으면 그쪽을 읽습니다.
        project.subtitleTracks = [translated]
        #expect(EditorDubbing.reading(in: project) == .translation && EditorDubbing.track(in: project, selected: nil)?.id == translated.id)
    }

    @Test func oneLineKeepsItsPlace() throws {
        let list = [cue(10, 12, "가", "화자 1"), cue(13, 15, "나", "화자 1")]
        let project = EditorDubbing.placing(made(EditorDubbing.lines(list, range: nil, voices: [:])), language: "ko", range: nil, in: project(list))
        let first = try #require(project.audioTracks.first { $0.dub?.text == "가" })
        let next = EditorDubbing.replacing(first.id, with: URL(filePath: "/new.wav"), duration: 6, voice: .manBright, text: "가!", in: project)
        let clip = try #require(next.audioTracks.first { $0.id == first.id })
        #expect(clip.timelineStart == 10 && clip.timelineEnd <= 13.001 && clip.dub?.voice == .manBright && clip.lane == first.lane)
    }
}
