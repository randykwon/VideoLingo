import Foundation
import Testing
@testable import VideoLingoCore

private func bare(_ s: String) -> String { s.filter { !$0.isWhitespace } }
private let ko = CaptionPhrasing.Limits(maxChars: 16)

private func lines(_ text: String, _ limits: CaptionPhrasing.Limits = ko, marks: Set<Int> = []) -> [String] {
    CaptionPhrasing.pieces(CaptionPhrasing.tokens(text, maxChars: limits.maxChars), limits: limits, marks: marks).flatMap(\.lines)
}

/// 낱말마다 같은 길이로 말한 것처럼 시각을 붙입니다. `pauses`는 그 번호 낱말 앞의 쉬는 시간.
private func spoken(_ text: String, from: Double, each: Double = 0.4, pauses: [Int: Double] = [:]) -> [SpokenWord] {
    var t = from
    return text.split(separator: " ").enumerated().map { i, w in
        t += pauses[i] ?? 0
        defer { t += each }
        return SpokenWord(String(w), t, t + each)
    }
}

@Test func captionsBreakWhereTheMeaningDoes() {
    let samples = [
        "오늘 저희 프로그램에서는 인공지능이 방송 편집을 어떻게 바꾸고 있는지 현장의 목소리를 직접 들어 보겠습니다",
        "비가 많이 와서 밖에 나갈 수 없었지만 우리는 창가에 앉아 따뜻한 커피를 마시면서 이야기를 나눴습니다",
        "이 제품은 한 번 충전하면 최대 30 시간 동안 사용할 수 있고 방수 기능도 갖추고 있습니다",
    ]
    for text in samples {
        let made = lines(text)
        #expect(made.allSatisfy { $0.count <= 16 }, "\(made)")
        #expect(bare(made.joined()) == bare(text))
        // 의존명사·보조용언·단위로 줄을 시작하지 않습니다.
        #expect(!made.contains { $0.range(of: "^(?:수 |수$|것|있습니다|있고|있는지|없었|보겠습니다|시간|번 |동안)", options: .regularExpression) != nil }, "\(made)")
        // 꾸미는 말로 줄을 끝내지 않습니다.
        #expect(!made.contains { $0.range(of: "(?:^| )(?:이|한|최대|따뜻한|30)$", options: .regularExpression) != nil }, "\(made)")
    }
    let en = lines("We decided to stay at the hotel because the weather was terrible and the road to the beach was closed", .init(maxChars: 42))
    #expect(en.allSatisfy { $0.count <= 42 && $0.range(of: "\\b(?:the|to|at|a|was|and|because)$", options: .regularExpression) == nil }, "\(en)")
    let ja = lines("今日は北海道で一番有名な市場に行って新鮮な魚を食べてみたいと思います", .init(maxChars: 13))
    #expect(ja.joined() == "今日は北海道で一番有名な市場に行って新鮮な魚を食べてみたいと思います" && ja.allSatisfy { $0.count <= 13 }, "\(ja)")
    #expect(!ja.contains { "はがをにでとも".contains($0.first!) }, "\(ja)")
    // 띄어쓰기 없는 긴 글도 잃어버리지 않습니다.
    let long = String(repeating: "가", count: 50)
    #expect(lines(long).joined() == long && lines(long).allSatisfy { $0.count <= 16 })
}

@Test func modelMarksWinOverRulesButNotOverLimits() {
    let text = "우리 팀이 만든 새 앱은 누구나 쉽게 쓸 수 있습니다 그리고 무료입니다"
    #expect(lines(text, marks: [5, 9]).first == "우리 팀이 만든 새 앱은")
    // 표시가 하나뿐이라 덩어리가 넘쳐도 길이는 지킵니다.
    #expect(lines(text, marks: [9]).allSatisfy { $0.count <= 16 })
}

@Test func longCueIsSplitWhenTheWordsWereSpoken() {
    let text = "안녕하세요 오늘은 제주도 시장에 왔습니다 여기에서 가장 유명한 흑돼지를 먹어 보겠습니다"
    let words = spoken(text, from: 10, pauses: [5: 3])
    let cue = EditableSubtitleCue(startTime: 10, endTime: 18, text: "[화자 1] " + text).speaking(words)
    let made = CaptionPhrasing.split(cue, limits: ko)
    #expect(made.count == 2 && made[1].text.hasPrefix("여기에서"), "\(made.map(\.text))")
    // 여섯째 낱말은 3초 쉰 뒤 15초에 시작합니다. 글자 수로 나누면 14초쯤이 됩니다.
    #expect(abs(made[1].startTime - 15) < 0.01 && abs(made[0].endTime - 12.5) < 0.01)
    #expect(made[0].id == cue.id && made[1].id != cue.id && made[1].endTime == 18)
    #expect(made[1].spokenWords?.first == SpokenWord("여기에서", 15, 15.4))
    // 맞지 않는 시각은 쓰지 않습니다.
    var stretched = cue
    stretched.endTime = 26
    #expect(stretched.spokenWords == nil && abs(CaptionPhrasing.split(stretched, limits: ko)[1].startTime - 15) > 0.1)
    var rewritten = cue
    rewritten.text = "Hello today we came to the market in Jeju and we will eat the most famous pork here"
    #expect(rewritten.spokenWords == nil)
    var typo = cue
    typo.text = cue.text.replacingOccurrences(of: "흑돼지를", with: "흑돼지 구이를")
    #expect(typo.spokenWords != nil && abs(CaptionPhrasing.split(typo, limits: ko)[1].startTime - 15) < 0.05)
    // 옮기기만 한 자막은 시각도 따라갑니다.
    var moved = cue
    moved.startTime += 5; moved.endTime += 5
    #expect(moved.spokenWords?.first?.start == 15)
}

@Test func modelAnswerIsCheckedAndOnlyOverflowIsAskedAgain() {
    let a = EditableSubtitleCue(startTime: 0, endTime: 6, text: "오늘은 제주도에서 가장 유명한 시장에 가 보겠습니다 정말 기대됩니다")
    let b = EditableSubtitleCue(startTime: 6, endTime: 12, text: "비가 와서 밖에 나갈 수 없었지만 즐거운 하루였습니다")
    let track = EditableSubtitleTrack(language: "ko", cues: [a, b, .init(startTime: 12, endTime: 13, text: "짧은 자막")])
    let asks = CaptionMarks.asks(track, maxChars: 16)
    #expect(asks.map(\.id) == [a.id, b.id])
    let first = CaptionMarks.read(#"{"lines":[{"n":1,"text":"오늘은 제주도에서 | 가장 유명한 시장에 가 보겠습니다 | 정말 기대됩니다"},{"n":2,"text":"비가 와서 | 밖에 못 나갔지만 | 즐거웠습니다"}]}"#, for: asks)
    // 글을 고친 답은 통째로 버리고, 넘친 덩어리는 그 부분만 다시 묻습니다.
    #expect(first.marks == [.init(id: a.id, breaks: [2, 7])])
    #expect(first.again == [.init(id: a.id, text: "가장 유명한 시장에 가 보겠습니다", maxChars: 16, offset: 2), asks[1]])
    let second = CaptionMarks.read(#"{"lines":[{"n":1,"text":"가장 유명한 시장에 | 가 보겠습니다"},{"n":2,"text":"비가 와서 | 밖에 나갈 수 없었지만 | 즐거운 하루였습니다"}]}"#, for: first.again)
    #expect(second.again.isEmpty && CaptionMarks.table(first.marks + second.marks) == [a.id: [2, 5, 7], b.id: [2, 6]])
    #expect(CaptionMarks.read("모르겠습니다", for: asks).again == asks)

    var p = VideoEditProject(clips: [.init(sourcePath: "/a.mp4", sourceDuration: 60)], subtitleTracks: [track])
    #expect(p.phraseSubtitles(marks: first.marks + second.marks) == 2)
    let cues = p.subtitleTracks[0].cues
    #expect(bare(cues.map(\.text).joined()) == bare(track.cues.map(\.text).joined()))
    #expect(cues.allSatisfy { $0.text.split(separator: "\n").allSatisfy { $0.count <= 16 } })
    #expect(p.phraseSubtitles() == 0) // 한 번 더 해도 그대로
    var talk = VideoEditProject(clips: p.clips, subtitleTracks: [.init(cues: [.init(startTime: 0, endTime: 3, text: "- 어디 가세요?\n- 집에요")])])
    #expect(talk.phraseSubtitles() == 0)
}

@Test func wordTimesSurviveStorageAndSentenceGrouping() throws {
    let job = UUID()
    let text = "안녕하세요. 오늘은 시장에 갑니다."
    let words = spoken(text, from: 1, pauses: [1: 2])
    let segment = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 10, text: text, cues: [.init(startTime: 1, endTime: 5, text: text, words: words)])
    let back = try WireCodec.decode(TranscriptSegment.self, from: WireCodec.encode(segment))
    #expect(back.cues?.first?.words == words)
    // 옛 자료에는 낱말 시각이 없습니다.
    let old = try JSONDecoder().decode(TranscriptCue.self, from: Data(#"{"startTime":1,"endTime":2,"text":"네"}"#.utf8))
    #expect(old.words == nil)
    let items = SentenceAlignmentGrouper.group(transcript: [back], translations: [:])
    #expect(items.count == 2 && abs(items[1].startTime - 3.4) < 0.01 && items[1].words.map(\.text) == ["오늘은", "시장에", "갑니다."], "\(items.map(\.startTime))")
    let chunk = TranscriptTextSanitizer.assignChunkCues(back.cues!, extractionStart: 58, chunkStart: 58, chunkEnd: 120, isLastChunk: false)
    #expect(chunk.first?.words?.first?.start == 59)
    // whisper.cpp: 한글이 중간에 끊긴 토큰
    let tokens = [SpokenWord("[_BEG_]", 0, 0), .init(" 안녕", 0, 0.4), .init("\u{FFFD}", 0.4, 0.5), .init("\u{FFFD}", 0.5, 0.7), .init("세요", 0.7, 1), .init(" 네", 1.5, 2)]
    #expect(SpokenWord.aligned(tokens, to: "안녕하세요 네") == [.init("안녕", 0, 0.4), .init("하", 0.4, 0.7), .init("세요", 0.7, 1), .init("네", 1.5, 2)])
}

@Test func manualSplitUsesSpeechAndPhrasing() {
    let text = "비가 와서 밖에 나갈 수 없었습니다"
    var p = VideoEditProject(clips: [.init(sourcePath: "/a.mp4", sourceDuration: 60)], subtitleTracks: [.init(cues: [EditableSubtitleCue(startTime: 0, endTime: 4, text: text).speaking(spoken(text, from: 0, pauses: [2: 1.6]))])])
    let track = p.subtitleTracks[0].id, cue = p.subtitleTracks[0].cues[0].id
    let made = EditTimelineEngine.splitCue(in: p, trackID: track, cueID: cue, at: 2.2).project
    #expect(made.subtitleTracks[0].cues.map(\.text) == ["비가 와서", "밖에 나갈 수 없었습니다"])
    #expect(made.subtitleTracks[0].cues[1].spokenWords?.count == 4)
    p.subtitleTracks[0].cues[0].speech = nil
    #expect(EditTimelineEngine.splitCue(in: p, trackID: track, cueID: cue).project.subtitleTracks[0].cues.map(\.text) == ["비가 와서", "밖에 나갈 수 없었습니다"])
}

@Test func splittingSubtitlesIsUnderstoodInChat() {
    for text in ["긴 자막을 의미 단위로 나눠줘", "자막을 자연스럽게 끊어줘", "자막 줄바꿈 정리해줘", "자막이 너무 길어 보기 좋게 나눠 주세요"] {
        #expect(EditAgentIntent.asksToPhrase(text), "\(text)")
    }
    for text in ["5초 자막을 둘로 나눠줘", "자막 나누지 마", "영상을 자막마다 나눠줘", "자막은 어떻게 나눠?", "자막을 반말로 바꿔줘", "20초에서 나눠줘", "첫 자막 나눠줘", "긴 자막 나눠주고 화면은 세로로 바꿔줘"] {
        #expect(!EditAgentIntent.asksToPhrase(text), "\(text)")
    }
}
