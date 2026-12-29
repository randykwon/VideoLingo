import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct SpeakerTimelineTests {
    private let job = UUID()

    private func segment(_ cues: [TranscriptCue], notes: [String]? = nil) -> TranscriptSegment {
        TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 60, text: cues.map(\.text).joined(separator: "\n"),
                          cues: cues, qualityNotes: notes)
    }

    private func translation(_ segment: TranscriptSegment, _ text: String) -> TranslationSegment {
        TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: "m", text: text)
    }

    @Test func numbersFollowWhoSpeaksFirst() {
        let timeline = SpeakerTimeline(turns: [
            .init(speaker: 7, start: 5, end: 8), .init(speaker: 2, start: 0, end: 4), .init(speaker: 7, start: 10, end: 12)
        ])
        #expect(timeline.turns.map(\.speaker) == [0, 1, 1])
        #expect(timeline.speakerCount == 2)
    }

    @Test func dropsInvalidAndMomentarySpeakers() {
        let timeline = SpeakerTimeline(turns: [
            .init(speaker: 0, start: 0, end: 5), .init(speaker: 1, start: 5, end: 5.3), .init(speaker: 0, start: .nan, end: 9), .init(speaker: 0, start: 9, end: 8)
        ])
        #expect(timeline.turns == [.init(speaker: 0, start: 0, end: 5)])
        // 전부 짧으면 하나도 버리지 않습니다.
        #expect(SpeakerTimeline(turns: [.init(speaker: 3, start: 0, end: 0.5)]).turns.count == 1)
    }

    @Test func labelsByLongestOverlapAndNearestTurn() {
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 4), .init(speaker: 1, start: 4, end: 10)])
        let cues = timeline.labeled([
            TranscriptCue(startTime: 1, endTime: 5, text: "안녕하세요"),
            TranscriptCue(startTime: 3.5, endTime: 6, text: "[화자 9] 반갑습니다"),
            TranscriptCue(startTime: 20, endTime: 22, text: "[웃음] 하하")
        ], splits: true)
        #expect(cues.map(\.text) == ["[화자 1] 안녕하세요", "[화자 2] 반갑습니다", "[화자 2] [웃음] 하하"])
    }

    @Test func splitsLineWhereSpeakerChanges() {
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 2, end: 4)])
        let cue = TranscriptCue(startTime: 0, endTime: 4, text: "How are you? Fine, thanks.", words: [
            .init("How", 0, 0.5), .init("are", 0.5, 1), .init("you?", 1, 1.8), .init("Fine,", 2.1, 2.8), .init("thanks.", 2.8, 3.6)
        ])
        let split = timeline.labeled([cue], splits: true)
        #expect(split.map(\.text) == ["[화자 1] How are you?", "[화자 2] Fine, thanks."])
        #expect(split[0].endTime <= split[1].startTime)
        #expect(split.map { $0.words?.count } == [3, 2])
        #expect(split.first?.startTime == 0 && split.last?.endTime == 4)
        // 번역된 줄은 나누지 않습니다.
        #expect(timeline.labeled([cue], splits: false).count == 1)
    }

    @Test func splitsTextWithoutSpaces() {
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 2, end: 4)])
        let cue = TranscriptCue(startTime: 0, endTime: 4, text: "元気ですか。はい、元気です。", words: [
            .init("元気", 0, 0.8), .init("ですか", 0.8, 1.8), .init("はい", 2.1, 2.5), .init("元気", 2.6, 3), .init("です", 3, 3.5)
        ])
        #expect(timeline.labeled([cue], splits: true).map(\.text) == ["[화자 1] 元気ですか。", "[화자 2] はい、元気です。"])
    }

    @Test func ignoresBlipsAndChangedText() {
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 2, end: 4)])
        let blip = TranscriptCue(startTime: 0, endTime: 2.2, text: "하나 둘 셋", words: [.init("하나", 0, 1), .init("둘", 1, 1.9), .init("셋", 2, 2.2)])
        #expect(timeline.labeled([blip], splits: true).map(\.text) == ["[화자 1] 하나 둘 셋"])
        let edited = TranscriptCue(startTime: 0, endTime: 4, text: "고친 글", words: [.init("원래", 0, 1.9), .init("글자", 2.1, 4)])
        #expect(timeline.labeled([edited], splits: true).count == 1)
    }

    @Test func emptyTimelineLeavesResultUntouched() {
        let original = segment([TranscriptCue(startTime: 0, endTime: 1, text: "그대로")])
        #expect(SpeakerTimeline(turns: []).labeled(original, splits: true) == original)
    }

    @Test func soundDescriptionsAreNotSpeakers() {
        let plain = segment([TranscriptCue(startTime: 0, endTime: 1, text: "[웃음] 하하"), TranscriptCue(startTime: 1, endTime: 2, text: "네")])
        #expect(SpeakerLines.labels(in: [plain]).isEmpty)
        let named = segment([TranscriptCue(startTime: 0, endTime: 1, text: "[진행자] 네"), TranscriptCue(startTime: 1, endTime: 2, text: "[손님] 네")])
        #expect(SpeakerLines.labels(in: [named]) == ["진행자", "손님"])
    }

    @Test func translationKeepsLabelsOnlyInFront() {
        let source = segment([
            TranscriptCue(startTime: 0, endTime: 1, text: "[화자 1] Hello"), TranscriptCue(startTime: 1, endTime: 2, text: "[화자 2] Hi")
        ], notes: [SpeakerTimeline.note])
        #expect(SpeakerLines.matching("[Speaker 1] 안녕 [화자 1]\n안녕하세요", to: source) == "[화자 1] 안녕\n[화자 2] 안녕하세요")
        // 줄 수가 달라도 아는 화자는 남기고, 글 속에 섞인 표시는 지웁니다.
        #expect(SpeakerLines.matching("[화자 1] 안녕 [화자 2] 안녕하세요", to: source) == "[화자 1] 안녕 안녕하세요")
        // 화자가 없는 원문의 번역은 건드리지 않습니다.
        let plain = segment([TranscriptCue(startTime: 0, endTime: 1, text: "Hello")])
        #expect(SpeakerLines.matching("[박수] 안녕", to: plain) == "[박수] 안녕")
        // 다만 모델이 지어낸 번호 표시는 뺍니다.
        #expect(SpeakerLines.matching("[화자 1] 안녕\n[Speaker 2] 네\n[웃음] 하하", to: plain) == "안녕\n네\n[웃음] 하하")
    }

    @Test func relabelingReplacesOldLabelsInTranslation() {
        let old = segment([TranscriptCue(startTime: 0, endTime: 2, text: "[진행자] A"), TranscriptCue(startTime: 2, endTime: 4, text: "[진행자] B")])
        let timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 2, end: 4)])
        let labels = SpeakerLines.labels(in: [old])
        let new = timeline.labeled(old, removing: labels, splits: false)
        #expect(new.text == "[화자 1] A\n[화자 2] B")
        #expect(new.id == old.id && new.qualityNotes == [SpeakerTimeline.note])
        #expect(SpeakerLines.matching("[진행자] 가\n[진행자] 나", to: new, removing: labels) == "[화자 1] 가\n[화자 2] 나")
        // 줄 수가 달라 짝을 모르면 뜻이 바뀐 옛 번호를 남기지 않습니다.
        #expect(SpeakerLines.matching("[화자 1] 가 나", to: new, removing: labels, renumbered: true) == "가 나")
    }

    @Test func assignChangesOneLineAndItsTranslation() {
        let source = segment([
            TranscriptCue(startTime: 0, endTime: 2, text: "[화자 1] A"), TranscriptCue(startTime: 2, endTime: 4, text: "[화자 1] B")
        ], notes: [SpeakerTimeline.note])
        let other = TranslationSegment(transcriptID: UUID(), jobID: job, targetLanguage: "ko", text: "[화자 1] 다른 구간")
        let (changed, translated) = SpeakerLines.assign("화자 2", from: 2, to: 4, in: source,
                                                        translations: [translation(source, "[화자 1] 가\n[화자 1] 나"), other])
        #expect(changed.text == "[화자 1] A\n[화자 2] B")
        #expect(translated.map(\.text) == ["[화자 1] 가\n[화자 2] 나", "[화자 1] 다른 구간"])
    }

    @Test func renamedSpeakerStaysForNewLines() throws {
        var timeline = SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 2), .init(speaker: 1, start: 2, end: 4)])
        timeline.rename("화자 2", to: "민수")
        timeline.rename("민수", to: "영희")
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try timeline.save(to: folder)
        let loaded = try #require(SpeakerTimeline.load(from: folder))
        #expect(loaded == timeline)
        #expect(loaded.labeled([TranscriptCue(startTime: 2, endTime: 4, text: "네")], splits: true).first?.text == "[영희] 네")
        #expect(SpeakerTimeline.load(from: folder.appending(path: "없음")) == nil)
    }

    /// 예전 자료는 일부 줄에만 화자가 있습니다.
    @Test func renamingOldResultKeepsNameAsSpeaker() {
        let old = segment([
            TranscriptCue(startTime: 0, endTime: 1, text: "[화자 1] A"), TranscriptCue(startTime: 1, endTime: 2, text: "B"), TranscriptCue(startTime: 2, endTime: 3, text: "C")
        ])
        let renamed = SpeakerLines.rename("화자 1", to: "민수", in: old)
        #expect(renamed.cues?.map(\.text) == ["[민수] A", "B", "C"])
        #expect(SpeakerLines.labels(in: [renamed]) == ["민수"])
        #expect(SpeakerLines.rename("화자 5", to: "민수", in: old) == old)
    }

    @Test func exportCanLeaveSpeakersOut() {
        let source = segment([
            TranscriptCue(startTime: 0, endTime: 1, text: "[화자 1] Hello"), TranscriptCue(startTime: 1, endTime: 2, text: "[민수] [laughs] Hi")
        ], notes: [SpeakerTimeline.note])
        let translated = [source.id: translation(source, "[화자 1] 안녕\n[민수] [웃음] 안녕")]
        let with = SubtitleExporter.srt(transcript: [source], translations: translated)
        let without = SubtitleExporter.srt(transcript: [source], translations: translated, speakers: false)
        #expect(with.contains("[화자 1] 안녕") && with.contains("[민수] [웃음] 안녕"))
        #expect(!without.contains("화자 1") && !without.contains("민수") && without.contains("[웃음] 안녕"))
    }

    @Test func savedSpeakersSurviveReopening() throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(filePath: file.path + suffix)) } }
        let source = segment([TranscriptCue(startTime: 0, endTime: 1, text: "[화자 1] A", words: [.init("A", 0, 1)])], notes: [SpeakerTimeline.note])
        do {
            let store = try JobStore(url: file)
            try store.createJob(id: job, mediaURL: URL(filePath: "/tmp/sample.mp4"), options: ProcessingOptions(speakerDiarization: true, speakerCount: 2))
            var english = translation(source, "[화자 1] a")
            english = TranslationSegment(transcriptID: source.id, jobID: job, targetLanguage: "en", modelID: "m2", text: english.text)
            try store.saveSpeakerResolvedResults(transcripts: [source], translations: [translation(source, "[화자 1] 가"), english], snapshot: JobSnapshot(id: job))
        }
        let reopened = try JobStore(url: file)
        #expect(try reopened.transcript(jobID: job) == [source])
        #expect(Set(try reopened.allTranslations(jobID: job).map(\.targetLanguage)) == ["ko", "en"])
        #expect(try reopened.processingOptions(jobID: job)?.speakerCount == 2)
    }

    /// 이 기능이 없던 버전이 저장한 설정, 작업 요청, 상태도 그대로 열립니다.
    @Test func readsValuesSavedBeforeThisFeature() throws {
        func without(_ keys: [String], _ data: Data) throws -> Data {
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for key in keys { object[key] = nil }
            return try JSONSerialization.data(withJSONObject: object)
        }
        let options = try WireCodec.decode(ProcessingOptions.self, from: without(["speakerDiarization", "speakerCount"], WireCodec.encode(ProcessingOptions(speakerDiarization: true, speakerCount: 3))))
        #expect(options.speakerDiarization == nil && options.speakerCount == nil)
        let snapshot = try WireCodec.decode(JobSnapshot.self, from: without(["speakerNote"], WireCodec.encode(JobSnapshot(id: job))))
        #expect(snapshot.speakerNote == nil)
        let url = URL(filePath: "/tmp/a")
        let request = StartJobRequest(jobID: job, mediaURL: url, securityScopedBookmark: nil, options: options, databaseURL: url, workspaceURL: url, speakerTask: .redo)
        #expect(try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(request)).speakerTask == .redo)
        #expect(try WireCodec.decode(StartJobRequest.self, from: without(["speakerTask"], WireCodec.encode(request))).speakerTask == nil)
    }
}
