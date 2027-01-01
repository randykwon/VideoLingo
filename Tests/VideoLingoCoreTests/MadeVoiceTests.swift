import Foundation
import Testing
@testable import VideoLingoCore

struct MadeVoiceTests {
    @Test func namesAndPitchesMatchTheWorkerScript() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appending(path: "tools/RemoteWorker/tts_server.py"), encoding: .utf8)
        var found: [String: Double] = [:]
        for match in script.matches(of: #/    "((?:wo)?man[A-Z]\w+)": \(".+", (\d+)\),/#) { found[String(match.1)] = Double(match.2) }
        #expect(found == Dictionary(uniqueKeysWithValues: SpeechVoice.made.map { ($0.rawValue, $0.pitch) }))
        #expect(SpeechVoice.made.count { $0.isWoman } == 5 && SpeechVoice.made.count == 10)
        // 남녀를 가르는 높이를 넘나들면 원본에 맞춰 고를 수 없습니다.
        #expect(SpeechVoice.allCases.allSatisfy { ($0.pitch > VoiceMatch.border) == $0.isWoman })
    }

    @Test func madeVoicesAreSentByTheirOwnNameOnlyToWorkersThatHaveThem() throws {
        let url = try #require(URL(string: "http://10.0.0.2:8848"))
        let plain = SpeechWorker(name: "a", baseURL: url, token: "k"), rich = SpeechWorker(name: "b", baseURL: url, token: "k", madeVoices: [.manDeep])
        #expect(plain.speaks(.womanLow) && !plain.speaks(.manDeep) && rich.speaks(.manDeep) && !rich.speaks(.manElder))
        let body = try JSONDecoder().decode([String: String].self, from: try #require(rich.request(text: "a", language: "ko", voice: .manDeep).httpBody))
        #expect(body["voice"] == "manDeep")
        #expect(rich.sampleRequest(.manDeep).url?.path == "/v1/audio/voices/manDeep" && rich.sampleRequest(.manDeep).value(forHTTPHeaderField: "Authorization") == "Bearer k")
        // 새 목소리를 모르던 때 저장한 워커도 읽습니다.
        let old = try JSONDecoder().decode(SpeechWorker.self, from: Data(#"{"name":"a","baseURL":"http://a","token":"","engine":"voxcpm2"}"#.utf8))
        #expect(!old.speaks(.manDeep) && old.speaks(.man))
    }

    @Test func automaticChoiceUsesOnlyVoicesThatAreReady() {
        let men = (1...8).map { "화자 \($0)" }, tones = Dictionary(uniqueKeysWithValues: men.map { ($0, VoiceTone(pitch: 120)) })
        #expect(EditorDubbing.voices(for: men, chosen: [:], tones: tones).values.allSatisfy { !$0.isMade && !$0.isWoman })
        let many = EditorDubbing.voices(for: men, chosen: [:], tones: tones, among: SpeechVoice.allCases)
        #expect(Set(many.values).count == 8 && many.values.allSatisfy { !$0.isWoman } && many["화자 1"] == .manSoft)
    }
}
