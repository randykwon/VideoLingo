import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct PeopleBankVoiceTests {
    private func face(_ v: [Float]) -> FaceBank.Face { .init(backend: "CoreML", quality: 0.8, embedding: v) }

    @Test func keepsVoiceAcrossSaveMergeAndOldFiles() throws {
        let a = UUID(), b = UUID()
        var bank = FaceBank(people: [.init(id: a, name: "지수", faces: [face([1, 0])]), .init(id: b, name: "", faces: [face([0, 1])])])
        bank.setVoice(tone: VoiceTone(pitch: 220), dubbing: .womanBright, for: b)
        bank.setVoice(tone: VoiceTone(pitch: 180, isMixed: true), for: b)
        #expect(bank[b]?.voice == .init(tone: VoiceTone(pitch: 220), dubbing: .womanBright))
        #expect(bank.dubbingVoices(for: ["지수", "화자 1"]).isEmpty)
        bank.merge([a, b])
        #expect(bank.dubbingVoices(for: ["지수", "화자 1"]) == ["지수": .womanBright])
        let data = try JSONEncoder().encode(bank)
        #expect(try JSONDecoder().decode(FaceBank.self, from: data) == bank)
        // 목소리가 없던 때의 파일도 읽습니다.
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["people"] = (old["people"] as? [[String: Any]])?.map { $0.filter { $0.key != "voice" } }
        #expect(try JSONDecoder().decode(FaceBank.self, from: JSONSerialization.data(withJSONObject: old)).people.first?.voice == nil)
        bank.removeVoice(of: a)
        #expect(bank[a]?.voice == nil)
    }

    @Test func sameNameTwiceIsNotGuessedAndOffscreenPersonGetsTheFace() {
        var bank = FaceBank(people: [.init(name: "민호", faces: [face([1, 0])]), .init(name: "민호", faces: [face([0, 1])])])
        for person in bank.people { bank.setVoice(dubbing: .man, for: person.id) }
        #expect(bank.person(named: "민호") == nil && bank.dubbingVoices(for: ["민호"]).isEmpty)
        let narrator = UUID()
        let heard = FaceBank(people: [.init(id: narrator, name: "해설")])
        #expect(heard.destination(for: [[1, 0]], backend: "CoreML", name: "해설", asked: true) == .existing(narrator))
        #expect(heard.destination(for: [[1, 0]], backend: "CoreML", name: "지수", asked: true) == .new)
    }

    private func project() -> (VideoEditProject, [RecognizedPerson]) {
        let cues = [(1.0, "지수", "안녕"), (10, "민호", "반가워"), (20, "지수", "할인 중이야")].map { EditableSubtitleCue(startTime: $0.0, endTime: $0.0 + 3, text: $0.2, speaker: $0.1) }
        let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 60)], subtitleTracks: [EditableSubtitleTrack(cues: cues)])
        return (project, [RecognizedPerson(name: "지수", colorHex: "#000000", appearances: [.init(sourcePath: "/a.mp4", sourceDuration: 60, startTime: 0, endTime: 30)])])
    }

    @Test func chatFindsWhenAPersonSpeaks() {
        let (project, people) = project(), entries = PersonIndex.entries(people: people, in: project)
        let spoken = EditRequestPlan.read("지수가 말하는 장면만 남겨줘", project: project, people: entries)
        #expect(spoken.tasks.first?.area == [1..<4, 20..<23])
        // 인물 스캔을 하지 않아도 자막의 화자로 찾습니다.
        #expect(EditRequestPlan.read("민호가 말하는 부분은 잘라줘", project: project, people: []).tasks.first?.area == [10..<13])
        #expect(EditRequestPlan.read("지수가 나오는 장면만 남겨줘", project: project, people: entries).tasks.first?.area == [0..<30])
        let looked = EditAgentGrounding.runRead(tool: "find_moments", args: ["speaker": "지수", "said": "할인"], project: project, people: entries)
        #expect(looked.contains("20.0~23.0초"))
        #expect(EditMoments.find([.speaks("지수")], project: VideoEditProject(), people: []).isComplete == false)
    }

    @Test func castBlockJoinsScreenSpeechAndBank() {
        let (project, people) = project(), id = UUID()
        var bank = FaceBank(people: [.init(id: id, name: "민호")])
        bank.setVoice(tone: VoiceTone(pitch: 110), for: id)
        let lines = EditAgentGrounding.castBlock(project, people: people, bank: bank, request: "민호 부분 찾아줘").split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[1] == "- 민호 · 대사 1줄 3초 · 낮은 목소리 · 인물 뱅크에 등록됨")
        #expect(lines[2] == "- 지수 · 화면 30초 · 대사 2줄 6초")
        #expect(EditAgentGrounding.castBlock(VideoEditProject(), people: [], bank: bank).isEmpty)
    }
}
