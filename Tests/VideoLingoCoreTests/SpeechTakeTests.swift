import Foundation
import Testing
@testable import VideoLingoCore

struct SpeechTakeTests {
    private let base = URL(filePath: "/s/line-ab12.wav")
    private func line(_ text: String, _ speaker: String?) -> DubbingLine { DubbingLine(start: 0, end: 1, text: text, speaker: speaker) }

    @Test func takesHaveTheirOwnFiles() {
        let second = SpeechTake.file(base, take: 2)
        #expect(second.lastPathComponent == "line-ab12-t2.wav" && SpeechTake.file(base, take: 0) == base)
        #expect(SpeechTake.take(of: second, from: base) == 2 && SpeechTake.take(of: base, from: base) == 0)
        #expect(SpeechTake.take(of: URL(filePath: "/s/line-ab12-t2.m4a"), from: base) == nil)
        #expect(SpeechTake.take(of: URL(filePath: "/s/line-ab123.wav"), from: base) == nil)
    }

    @Test func serverSeedsStayInRangeAndDiffer() {
        #expect((0...2).map { SpeechTake.seed(take: 0, retry: $0) } == [0, 1, 2], "처음 만드는 음성은 전과 같습니다")
        #expect(Set((0..<10).map { SpeechTake.seed(take: $0) }).count == 10)
        #expect((0..<40).allSatisfy { take in (0...2).allSatisfy { (0...9).contains(SpeechTake.seed(take: take, retry: $0)) } })
    }

    @Test func nextTakeResumesButNeverRepeats() {
        let other = URL(filePath: "/s/line-cd34.wav")
        var made: Set<URL> = []
        func next(_ takes: (Int, Int)) -> Int { SpeechTake.next(for: [(base, takes.0), (other, takes.1)]) { made.contains($0) } }
        #expect(next((0, 0)) == 1)
        made = [SpeechTake.file(base, take: 1)]
        #expect(next((0, 0)) == 1, "만들다 멈췄으면 이어서 합니다")
        made.insert(SpeechTake.file(other, take: 1))
        #expect(next((0, 0)) == 2, "되돌린 읽기를 다시 주지 않습니다")
        #expect(next((1, 0)) == 2, "일부만 다시 읽었어도 모두 새로 읽습니다")
        #expect(SpeechTake.next(for: []) { _ in true } == 1)
    }

    @Test func onlyChosenSpeakersGetNewSpeech() {
        let lines = [line("가", "화자 1"), line("나", "화자 2"), line("다", nil)]
        let old = ["a", "b", "c"].map { URL(filePath: "/s/line-\($0).wav") }, new = ["x", "y", "z"].map { URL(filePath: "/s/line-\($0).wav") }
        var ledger = SpeechLedger()
        for (line, file) in zip(lines, old) { ledger.record(file, for: line, language: "ko") }
        func choose(_ who: Set<String>?, _ bases: [URL], _ made: [URL], _ ledger: SpeechLedger) -> [String] {
            ledger.choose(lines, language: "ko", remaking: who, bases: bases, older: bases) { made.contains($0) }.map(\.lastPathComponent)
        }
        #expect(choose(["화자 1"], old, old, ledger) == ["line-a-t1.wav", "line-b.wav", "line-c.wav"])
        #expect(choose(["화자 1"], new, old, ledger) == ["line-x.wav", "line-b.wav", "line-c.wav"], "엔진을 바꿔도 나머지는 그대로입니다")
        #expect(choose([""], old, old, ledger)[2] == "line-c-t1.wav")
        #expect(choose(nil, new, old, ledger) == ["line-x.wav", "line-y.wav", "line-z.wav"])
        #expect(choose(["화자 1"], old, old, SpeechLedger()) == ["line-a-t1.wav", "line-b.wav", "line-c.wav"], "기록이 없던 더빙도 됩니다")
        let again = SpeechTake.file(old[0], take: 1)
        ledger.record(again, for: lines[0], language: "ko")
        #expect(choose(nil, old, old + [again], ledger)[0] == "line-a-t1.wav", "모두 만들 때도 다시 만든 음성을 씁니다")
        #expect(choose(["화자 1"], old, old + [again], ledger)[0] == "line-a-t2.wav")
    }

    @Test func requestKeepsTheSpeakers() throws {
        let url = URL(filePath: "/tmp/a")
        var job = StartJobRequest(jobID: UUID(), mediaURL: url, securityScopedBookmark: nil, options: ProcessingOptions(), databaseURL: url, workspaceURL: url)
        #expect(try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(job)).remakingSpeakers == nil)
        job.remakingSpeakers = ["화자 1"]
        #expect(try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(job)).remakingSpeakers == ["화자 1"])
    }

    @Test func remakingKeepsPlacesAndOtherSpeakers() throws {
        let cues = [(0.0, "화자 1", "하나"), (4, "화자 2", "둘"), (10, "화자 1", "셋")].map { EditableSubtitleCue(startTime: $0.0, endTime: $0.0 + 3, text: $0.2, speaker: $0.1) }
        var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 60)], subtitleTracks: [EditableSubtitleTrack(cues: cues)])
        let first = EditorDubbing.lines(cues, range: nil, voices: ["화자 2": .man]).map { EditorDubbing.Made(line: $0, file: URL(filePath: "/s/\($0.text).wav"), duration: 2) }
        project = EditorDubbing.placing(first, language: "ko", range: nil, in: project)
        // 첫 줄은 옮기고 음량을 줄이고 둘로 잘랐습니다.
        let index = try #require(project.audioTracks.firstIndex { $0.dub?.text == "하나" })
        project.audioTracks[index].timelineStart = 0.5
        project.audioTracks[index].volume = 0.4
        project.audioTracks[index].segment?.end = 1
        var rest = AudioBGMTrack(sourcePath: project.audioTracks[index].sourcePath, sourceDuration: 2, timelineStart: 1.5, isLooping: false)
        rest.segment = AudioSourceRange(start: 1, end: 2, rate: 1, detachedID: nil, originallyMuted: false)
        rest.dub = project.audioTracks[index].dub
        rest.laneID = project.audioTracks[index].lane
        project.audioTracks.append(rest)

        let placed = EditorDubbing.placed(in: project)
        #expect(placed.map(\.text) == ["하나", "둘", "셋"] && placed[0].clips.count == 2, "자른 클립은 한 줄입니다")
        #expect(EditorDubbing.placed(in: project, range: 8..<20).map(\.text) == ["셋"])
        let made = placed.filter { $0.speaker == "화자 1" }.map { (line: $0, file: URL(filePath: "/s/new-\($0.text).wav"), duration: 9.0, voice: SpeechVoice.manLow) }
        let next = EditorDubbing.remaking(made, in: project)
        func clip(_ text: String, _ project: VideoEditProject) -> AudioBGMTrack? { project.audioTracks.first { $0.dub?.text == text } }
        #expect(next.audioTracks.count == 3 && clip("둘", next) == clip("둘", project), "다른 화자는 그대로입니다")
        let one = try #require(clip("하나", next))
        #expect(one.timelineStart == 0.5 && one.volume == 0.4 && one.dub?.voice == .manLow && one.sourcePath == "/s/new-하나.wav")
        #expect(one.timelineEnd <= 4.001, "길어져도 다른 화자의 다음 말과 겹치지 않습니다")

        // 더빙한 뒤 화자를 바꾼 줄은 바꾼 화자로 셉니다.
        project.subtitleTracks[0].cues[1].speaker = "화자 1"
        #expect(EditorDubbing.placed(in: project).allSatisfy { $0.speaker == "화자 1" })
        // 컷 편집으로 자막이 새로 만들어져도 같은 자리의 같은 말을 찾습니다.
        project.subtitleTracks[0].cues = cues.map { EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text, speaker: "민수") }
        #expect(EditorDubbing.placed(in: project).allSatisfy { $0.speaker == "민수" })
        // 똑같이 복사한 클립은 따로 둡니다.
        var copy = try #require(clip("셋", project))
        copy = AudioBGMTrack(sourcePath: copy.sourcePath, sourceDuration: 2, timelineStart: 30, isLooping: false)
        copy.segment = clip("셋", project)?.segment
        copy.dub = clip("셋", project)?.dub
        project.audioTracks.append(copy)
        #expect(EditorDubbing.placed(in: project).count == 4)
    }
}
