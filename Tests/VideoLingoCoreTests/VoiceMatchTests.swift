import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct VoiceMatchTests {
    @Test func picksLinesWorthComparing() {
        let lines = [
            DubbingLine(start: 0, end: 0.8, text: "네.", speaker: "화자 1"),
            DubbingLine(start: 10, end: 14, text: "오늘은 날씨가 참 좋네요.", speaker: "화자 1"),
            DubbingLine(start: 20, end: 25, text: "겹쳐서 말하는 긴 문장입니다.", speaker: "화자 1"),
            DubbingLine(start: 21, end: 24, text: "제 말 좀 들어 보세요.", speaker: "화자 2"),
            DubbingLine(start: 30, end: 33, text: "같이 산책하러 갈까요?", speaker: "화자 1"),
            DubbingLine(start: 40, end: 43, text: "화자가 없는 문장입니다."),
        ]
        #expect(VoiceMatch.samples(for: "화자 1", in: lines, limit: 2).map(\.start) == [10, 30])
        #expect(VoiceMatch.samples(for: "", in: lines).map(\.start) == [40])
        #expect(VoiceMatch.samples(for: "없는 사람", in: lines).isEmpty)
    }

    @Test func measuresPitch() throws {
        func voice(_ hz: Double) -> [Float] {
            // 배음이 많고 기본음이 약한, 말소리와 닮은 소리입니다.
            (0..<32_000).map { i in
                let t = Double(i) / 16_000
                var value = 0.0
                for n in 1...8 {
                    let loud = n == 1 ? 0.3 : 1 / Double(n)
                    value += sin(2 * Double.pi * hz * Double(n) * t) * loud
                }
                return Float(value * 0.2)
            }
        }
        for hz in [95.0, 130, 210, 320] {
            let found = try #require(VoiceMatch.pitch(voice(hz), sampleRate: 16_000))
            #expect(abs(found / hz - 1) < 0.03, "\(hz) → \(found)")
        }
        #expect(VoiceMatch.pitch([Float](repeating: 0, count: 32_000), sampleRate: 16_000) == nil)
        var random = SystemRandomNumberGenerator()
        #expect(VoiceMatch.pitch((0..<32_000).map { _ in Float.random(in: -0.3...0.3, using: &random) }, sampleRate: 16_000) == nil)
        #expect(VoiceMatch.pitch([], sampleRate: 16_000) == nil)
    }

    @Test func evensOutLines() throws {
        func result(_ hz: Double, _ voice: SpeechVoice) -> Double { hz * pow(2, VoiceMatch.shift(drift: VoiceMatch.drift(hz, from: voice), to: voice) / 1200) }
        #expect(abs(result(240, .woman) - 240) < 0.01 && abs(result(97, .man) - 97) < 0.01, "억양만큼 다른 줄은 그대로 둡니다")
        // 실제로 나온 높이들입니다. 어느 줄에서도 밝은 목소리가 보통 목소리보다 높아야 합니다.
        let heard = [190.0, 207, 231, 253, 275]
        let plain = heard.map { result($0, .woman) }, bright = heard.map { result($0, .womanBright) }, low = heard.map { result($0, .womanLow) }
        #expect(try #require(bright.min()) > #require(plain.max()))
        #expect(try #require(low.max()) < #require(plain.min()))
        #expect(VoiceMatch.shift(drift: nil, to: .manLow) == SpeechVoice.manLow.cents, "높이를 못 재면 고른 만큼만 옮깁니다")
        #expect(VoiceMatch.shift(drift: 700, to: .woman) == -500, "크게 옮기면 음색이 상합니다")
        #expect(VoiceMatch.shift(drift: 1200, to: .manLow) == SpeechVoice.manLow.cents, "한 옥타브 차이는 잘못 잰 것입니다")
        #expect(VoiceMatch.drift(0, from: .man) == nil)
    }

    @Test func tellsMenFromWomen() {
        #expect(VoiceMatch.tone([124, 125, 134, 137, 146, 152, 164, 188, 190, 192, 320])?.isLow == true)
        #expect(VoiceMatch.tone([192, 210, 231, 238])?.isLow == false)
        #expect(VoiceMatch.tone([192, 210, 231, 238])?.isMixed == false)
        #expect(VoiceMatch.tone([88, 118, 192, 195, 200, 231, 235, 238, 242, 258])?.isMixed == true)
        #expect(VoiceMatch.tone([110, 112, 115, 120, 300])?.isMixed == false, "한 줄은 외침이나 배경음일 수 있습니다")
        #expect(VoiceMatch.tone([]) == nil && VoiceMatch.tone([.nan]) == nil)
        #expect(VoiceMatch.tone([202, 210, 219], tracts: [1020, 1030, 1060])?.isLow == true, "들떠서 높아진 남자 목소리")
        #expect(VoiceMatch.tone([150, 155, 160], tracts: [1190, 1200, 1210])?.isLow == false, "낮게 말하는 여자 목소리")
        #expect(VoiceMatch.tone([202, 210, 219], tracts: [1020])?.isLow == false, "한 줄로는 정하지 않습니다")
        #expect(SpeakerCard.gender(VoiceMatch.tone([202, 210, 219], tracts: [1020, 1030, 1060])) == .male)
        #expect(SpeakerCard.gender(VoiceTone(pitch: 200, tract: 1140)) == nil)
    }

    @Test func findsClosestVoice() {
        let voices: [SpeechVoice: Double] = [.woman: 220, .womanLow: 190, .man: 120, .manLow: 105]
        #expect(VoiceMatch.closest(to: 100, among: voices) == .manLow)
        #expect(VoiceMatch.closest(to: 260, among: voices) == .woman)
        #expect(VoiceMatch.closest(to: 200, among: [:]) == nil)
    }

    @Test func ranksFacesBySpeaker() {
        func seen(_ speaker: String, _ frame: Int, _ face: [Float], _ quality: Double = 0.5) -> VoiceMatch.Sighting {
            .init(speaker: speaker, frame: frame, embedding: face, quality: quality)
        }
        let a: [Float] = [1, 0, 0], b: [Float] = [0, 1, 0], host: [Float] = [0, 0, 1]
        let list = [
            seen("1", 0, a, 0.4), seen("1", 0, host), seen("1", 1, a, 0.9), seen("1", 2, host),
            seen("2", 3, b), seen("2", 3, host), seen("2", 4, b), seen("2", 5, host),
        ]
        let faces = VoiceMatch.faces(list, threshold: 0.3)
        #expect(faces["1"]?.first == 2 && faces["1"]?.count == 2, "가장 잘 나온 얼굴이 앞에")
        #expect(faces["2"].map { list[$0[0]].embedding } == b)
        // 한 화면에 함께 나온 두 얼굴은 닮아도 다른 사람입니다.
        #expect(VoiceMatch.faces([seen("1", 0, a), seen("1", 0, a)], threshold: 0.3)["1"]?.count == 2)
        #expect(VoiceMatch.faces([], threshold: 0.3).isEmpty)
    }

    /// 같은 높이로 말해도 울림 간격으로 남녀가 갈립니다.
    @Test func tractIgnoresPitch() throws {
        func voice(_ hz: Double, scale: Double) -> [Float] {
            let rate = 16_000.0
            var out = [Double](repeating: 0, count: 24_000), phase = 0.0
            for index in out.indices { phase += hz / rate; if phase >= 1 { phase -= 1; out[index] = 1 } }
            for (formant, width) in [(500.0, 80.0), (1500, 100), (2500, 140), (3500, 180), (4500, 220)] {
                let radius = exp(-.pi * width / rate), turn = 2 * cos(2 * .pi * formant * scale / rate) * radius
                var one = 0.0, two = 0.0
                for index in out.indices { let next = out[index] + turn * one - radius * radius * two; two = one; one = next; out[index] = next }
            }
            let top = out.map(abs).max() ?? 1
            return out.map { Float($0 / top * 0.5) }
        }
        for hz in [120.0, 200] {
            let man = try #require(VoiceMatch.tract(voice(hz, scale: 1.02), sampleRate: 16_000))
            let woman = try #require(VoiceMatch.tract(voice(hz, scale: 1.2), sampleRate: 16_000))
            #expect(man < 1100 && woman > 1160, "\(hz)Hz: \(man), \(woman)")
        }
        #expect(VoiceMatch.tract([], sampleRate: 16_000) == nil && VoiceMatch.tract([Float](repeating: 0, count: 32_000), sampleRate: 16_000) == nil)
    }
}
