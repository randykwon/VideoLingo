import Foundation
import Testing
@testable import VideoLingoCore

@Suite("번역에 알려 줄 정보") struct TranslationBriefTests {
    private func segment(_ cues: [(Double, Double, String)], language: String = "ja", diarized: Bool = true) -> TranscriptSegment {
        let cues = cues.map { TranscriptCue(startTime: $0.0, endTime: $0.1, text: $0.2) }
        return TranscriptSegment(jobID: UUID(), chunkIndex: 0, startTime: 0, endTime: 60, text: cues.map(\.text).joined(separator: "\n"), language: language,
                                 cues: cues, qualityNotes: diarized ? [SpeakerTimeline.note] : [])
    }

    @Test func 음절을_셉니다() {
        #expect(TranslationBrief.syllables("안녕하세요.") == 5)
        #expect(TranslationBrief.syllables("20분") == 3 && TranslationBrief.syllables("2개") == 2 && TranslationBrief.syllables("365일") == 6)
        #expect(TranslationBrief.syllables("…") == 0 && TranslationBrief.syllables("OK 좋아") == 4)
    }

    @Test func 줄마다_말할_수_있는_길이를_정합니다() {
        let lines = segment([(0, 2, "[화자 1] 一"), (2, 3, "[화자 1] 二"), (5, 5.1, "[화자 2] 三")])
        let limits = TranslationBrief.limits(for: lines, next: nil, language: "ko")
        #expect(limits == [9...12, 4...7, 1...2])
        #expect(TranslationBrief.limits(for: lines, next: nil, language: "en").isEmpty)
        // 겹쳐 말한 줄은 제 길이를 씁니다.
        #expect(TranslationBrief.limits(for: segment([(0, 2, "一"), (0.5, 2, "二")]), next: nil, language: "ko-KR")[0].upperBound == 12)
    }

    private let source = "[화자 1] 一\n[화자 2] 二\n[화자 1] 三"
    private var script: TranslationScript {
        .init(source, brief: .init(speakers: ["화자 1": .init(gender: .female, level: .polite), "화자 2": .init(), "없는 화자": .init(gender: .male)],
                                   limits: [2...5, 2...6, 2...8]))
    }

    @Test func 번호와_길이와_아는_정보만_보냅니다() {
        #expect(script.numbered(only: [1]) == "2| ⟨2~6⟩ [화자 2] 二")
        #expect(script.numbered().split(separator: "\n").count == 3)
        #expect(script.speakers == "[화자 1] 여성, 존댓말을 씀")
        #expect(TranslationContextBuilder.buildPrompt(text: "一", previousContext: [], nextContext: [], glossary: [], speakers: script.speakers).contains("SPEAKERS:\n[화자 1]"))
        // 한 줄이고 알려 줄 것이 없으면 예전과 똑같이 보냅니다.
        let plain = TranslationScript("一")
        #expect(plain.numbered() == "一" && plain.rules.isEmpty && plain.speakers == nil)
        #expect(TranslationScript(source, brief: .init(limits: [1...2])).brief.limits.isEmpty)
    }

    @Test func 번호로_줄을_되찾습니다() {
        #expect(script.read("1| [화자 1] 하나\n3| ⟨2~8⟩ [화자 1] 셋") == [0: "[화자 1] 하나", 2: "[화자 1] 셋"])
        #expect(script.read("[화자 1] 하나\n[화자 2] 둘\n[화자 1] 셋").count == 3)
        #expect(script.read("[화자 1] 하나\n[화자 2] 둘").isEmpty)
        #expect(script.read("2| [화자 2] 둘", only: [1]) == [1: "[화자 2] 둘"])
        // 번호만 오고 글이 빈 줄은 못 받은 것입니다.
        #expect(script.read("1| [화자 1] 하나\n2| [화자 2]\n3| [화자 1] 셋").keys.sorted() == [0, 2])
        // 줄을 빠뜨리고 번호를 다시 매긴 답입니다.
        #expect(script.read("1| [화자 1] 하나\n2| [화자 1] 셋", strict: true).keys.sorted() == [0])
        #expect(TranslationScript("一").read("1| 하나") == [0: "하나"])
        #expect(TranslationScript("一\n二").read("10.5% 올랐다\n좋다") == [0: "10.5% 올랐다", 1: "좋다"])
    }

    @Test func 끝없이_되풀이한_줄은_못_받은_것으로_봅니다() {
        let loop = "좋습니다, " + String(repeating: "네가 ", count: 200)
        #expect(script.read("1| [화자 1] 하나\n2| [화자 2] \(loop)\n3| [화자 1] 셋").keys.sorted() == [0, 2])
        for text in ["ㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋㅋ", "아아아아아아아아아아 안 돼", String(repeating: "가나다라마바사 ", count: 8), "평범하게 긴 대사입니다. " + String(repeating: "ㅋ", count: 20) + " 정말 재미있어서 한참을 웃었던 이야기를 들려드리려고 합니다. 끝까지 들어 주세요."] {
            #expect(!TranslationScript.isRunaway(text))
        }
    }

    @Test func 못_받은_줄이_있어도_뒤_줄의_자리는_그대로입니다() {
        let text = script.joined([0: "[화자 1] 하나", 2: "[화자 1] 셋"])
        #expect(text == "[화자 1] 하나\n[화자 2] …\n[화자 1] 셋")
        #expect(DubbingPlan.spokenText("[화자 2] …", labels: ["화자 2"]).isEmpty)
        #expect(script.shown("1| ⟨2~5⟩ [화자 1] 하나\n2| [화자 2] 둘") == "[화자 1] 하나\n[화자 2] 둘")
    }

    @Test func 화자_뒤에_적은_번호도_대사에_남지_않습니다() {
        let source = TranslationScript((1...4).map { "[석삼] 말 \($0)" }.joined(separator: "\n"))
        #expect(source.read("[석삼] 1| [석삼] One\n[석삼] 2| Two\n[석삼] 4| [석삼] Four", strict: true) == [0: "[석삼] One", 1: "[석삼] Two", 3: "[석삼] Four"])
        // 번호가 겹치거나 깨졌어도 줄 수가 같으면 차례대로 쓰고 번호는 뗍니다.
        #expect(source.read("[석삼] 1| [석삼] One\n[석삼] 1/S| [석삼] Two\n[석삼] 2| Three\n2| [석삼] Four")
            == [0: "[석삼] One", 1: "[석삼] Two", 2: "[석삼] Three", 3: "[석삼] Four"])
        #expect(source.read("1| [석삼] 10 | 20\n2| b\n3| c\n4| d")[0] == "[석삼] 10 | 20")
    }

    @Test func 원문이_남은_줄만_다시_묻습니다() {
        let source = TranslationScript("[석삼] 누가 온다고?\n[서진] 라떼 주세요.\n[서진] 네")
        let texts = [0: "[석삼] 누가 온다고?", 1: "[서진] 라떼 please.", 2: "[서진] Yes"]
        #expect(source.untranslated(texts, target: "en") == [0, 1])
        #expect(source.untranslated(texts, target: "ko").isEmpty)
        #expect(source.untranslated(texts, target: "en", glossary: [.init(source: "라떼", target: "라떼")]) == [0])
        #expect(source.linePrompt(0) == "누가 온다고?")
        #expect(source.retranslated(texts[0]!, with: "\"Who's coming?\"", line: 0, target: "en") == "[석삼] Who's coming?")
        #expect(source.retranslated(texts[0]!, with: "누가 온다고?", line: 0, target: "en") == nil)
        #expect(source.retranslated(texts[0]!, with: " ", line: 0, target: "en") == nil)
        #expect(TranslationScript.leftover("そうです 東京", target: "zh") == 4 && TranslationScript.leftover("東京", target: "ja") == 0)
    }

    @Test func 부르는_말로_성별을_압니다() {
        let text = "석삼이 형 왔어? 석삼 형이 그랬어. 지수 누나! 지수누나는 서진 형수 서진 형제 민호 형 민호 누나 민호 형"
        #expect(SpeakerCard.gender(called: "이석삼", in: text) == .male && SpeakerCard.gender(called: "지수", in: text) == .female)
        #expect(SpeakerCard.gender(called: "서진", in: text) == nil && SpeakerCard.gender(called: "민호", in: text) == nil)
        #expect(SpeakerCard.gender(called: "광교형", in: "") == .male && SpeakerCard.gender(called: "화자 1", in: text) == nil)
        let voices = EditorDubbing.voices(for: ["이석삼"], chosen: [:], tones: ["이석삼": .init(pitch: 219)], genders: ["이석삼": .male])
        #expect(voices["이석삼"]?.isWoman == false)
    }

    @Test func 넘친_줄만_짧게_고칩니다() {
        let long = [0: "[화자 1] 정말로 아주 좋은 생각이에요", 1: "[화자 2] 둘이야", 2: "[화자 1] 3시에 회의실에서 만나요"]
        #expect(script.overlong(long) == [0, 2])
        #expect(script.shortenPrompt(long[0]!, line: 0) == "원문: 一\n정말로 아주 좋은 생각이에요 (12음절 → 5음절 이하) =>")
        #expect(script.shortened(long[0]!, with: "좋네요", line: 0) == "[화자 1] 좋네요")
        // 더 길거나, 지시를 베꼈거나, 말투가 바뀌었거나, 여러 줄이면 쓰지 않습니다.
        for answer in ["정말로 아주 매우 좋은 생각이에요", "5음절 이하로", "좋아요 → 좋네요", "좋네", "좋네요\n좋아요", ""] { #expect(script.shortened(long[0]!, with: answer, line: 0) == nil) }
        // 숫자나 용어를 잃은 답도 쓰지 않습니다.
        #expect(script.shortened(long[2]!, with: "회의실에서 봐요", line: 2) == nil)
        #expect(script.shortened(long[2]!, with: "3시에 봐요", line: 2, glossary: [.init(source: "三", target: "회의실")]) == nil)
        #expect(script.shortened(long[2]!, with: "3시에 봐요", line: 2) == "[화자 1] 3시에 봐요")
    }

    @Test func 말끝으로_말투를_압니다() {
        let polite = ["そうですね。", "行きましょうか", "今日は寒いです", "ありがとうございます"]
        #expect(SpeakerCard.level(of: polite, language: "ja") == .polite)
        #expect(SpeakerCard.level(of: ["それはいいね", "もう行くぞ", "早くしろよ"], language: "ja") == .casual)
        #expect(SpeakerCard.level(of: polite.prefix(2) + ["それはいいね", "もう行くぞ"], language: "ja") == nil)
        #expect(SpeakerCard.level(of: ["はい", "うん", "え"], language: "ja") == nil)
        #expect(SpeakerCard.level(of: polite, language: "en") == nil)
    }

    @Test func 확실한_목소리만_성별로_씁니다() {
        #expect(SpeakerCard.gender(.init(pitch: 210, isMixed: false)) == .female && SpeakerCard.gender(.init(pitch: 120, isMixed: false)) == .male)
        #expect(SpeakerCard.gender(.init(pitch: 165, isMixed: false)) == nil && SpeakerCard.gender(.init(pitch: 210, isMixed: true)) == nil && SpeakerCard.gender(nil) == nil)
    }

    @Test func 사용자가_정한_정보가_먼저입니다() {
        let lines = segment([(0, 2, "[화자 1] そうですね。"), (2, 4, "[화자 1] 今日は寒いです"), (4, 6, "[화자 1] ありがとうございます")])
        var timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 6)])
        timeline.hear(["화자 1": .init(pitch: 120, isMixed: false)])
        let heard = SpeakerCard.heard(in: [lines], timeline: timeline)
        #expect(heard == ["화자 1": .init(gender: .male, level: .polite)])
        #expect(SpeakerCard.merged(["화자 1": .init(gender: .female, note: "팀장")], with: heard)["화자 1"]?.line == "여성, 팀장, 존댓말을 씀")
        // 구간마다 번호가 다른 결과는 모으지 않습니다.
        #expect(SpeakerCard.heard(in: [segment([(0, 2, "[화자 1] そうですね。")], diarized: false)], timeline: timeline).isEmpty)
        #expect(SpeakerCard(note: " 가\n나 ").line == "가 나")
    }

    @Test func 잰_목소리는_이름을_바꿔도_따라갑니다() throws {
        var timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 4), .init(speaker: 1, start: 4, end: 8)])
        timeline.hear(["화자 1": .init(pitch: 120, isMixed: false), "화자 2": .init(pitch: 220, isMixed: false)])
        timeline.rename("화자 2", to: "지수")
        #expect(timeline.tone(of: "지수")?.pitch == 220 && timeline.tone(of: "화자 2") == nil)
        let moved = timeline.replacing([(start: 0, end: 1, label: "지수")])
        #expect(moved.tone(of: "지수")?.pitch == 220 && moved.tone(of: "화자 1")?.pitch == 120)
        #expect(try WireCodec.decode(SpeakerTimeline.self, from: WireCodec.encode(moved)) == moved)
    }

    @Test func 소리에서_화자마다_높이를_잽니다() {
        let rate = 16_000.0
        let samples = (0..<Int(rate * 12)).map { index -> Float in
            let time = Double(index) / rate, pitch = Int(time / 2) % 2 == 0 ? 110.0 : 220.0
            return Float((1...5).reduce(0) { $0 + sin(2 * .pi * pitch * Double($1) * time) / Double($1) } * 0.2)
        }
        var timeline = SpeakerTimeline(turns: (0..<6).map { .init(speaker: $0 % 2, start: Double($0) * 2, end: Double($0) * 2 + 2) })
        timeline.measureTones(samples, sampleRate: rate)
        #expect(abs((timeline.tone(of: "화자 1")?.pitch ?? 0) - 110) < 4 && abs((timeline.tone(of: "화자 2")?.pitch ?? 0) - 220) < 6)
    }
}
