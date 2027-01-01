import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct WorkerResultNameTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "worker-name-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func line(_ job: UUID, _ index: Int, _ text: String = "말", worker: String?) -> TranscriptSegment {
        TranscriptSegment(jobID: job, chunkIndex: index, startTime: Double(index) * 60, endTime: Double(index) * 60 + 5, text: text,
                          qualityNotes: worker.map { [WorkerNote.text(name: "맥북 · 에어", model: $0)] } ?? [])
    }
    private func names(_ store: MediaSidecarStore) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: store.directoryURL.path).filter { $0.hasSuffix(".json") }.sorted()
    }

    @Test func workerNoteKeepsNameAndModelApart() {
        let notes = ["검토", WorkerNote.text(name: "맥북 · 에어", model: "muse_glimmer")]
        #expect(WorkerNote.worker(in: notes) == "맥북 · 에어 · muse_glimmer")
        #expect(WorkerNote.model(in: notes) == "muse_glimmer")
        #expect(WorkerNote.qualityCount(notes) == 1)
        #expect(WorkerNote.worker(in: ["검토"]) == nil)
    }

    @Test func remoteResultsAreNamedAfterTheWorkersModelAndStillFound() throws {
        let root = try folder(), job = UUID(), media = root.appending(path: "a.mp4")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MediaSidecarStore(mediaURL: media, jobID: job, sttModel: "cohere", sourceLanguage: "ko")
        let lines = [line(job, 0, worker: "turbo"), line(job, 1, "", worker: nil)]
        let done = [TranslationSegment(transcriptID: lines[0].id, jobID: job, targetLanguage: "en", modelID: "qwen", text: "word",
                                       qualityNotes: [WorkerNote.text(name: "에어", model: "muse")])]
        try store.saveTranscripts(lines)
        try store.saveTranslations(done, language: "en", modelID: "qwen", transcripts: lines)
        #expect(try names(store) == ["stt-worker-turbo-ko.json", "translation-en-worker-muse.json"])
        // 작업의 모델 이름으로 그대로 찾아 이어 할 수 있습니다.
        #expect(try store.loadTranscripts().count == 2)
        #expect(try store.loadTranslations(language: "en", modelID: "qwen").map(\.text) == ["word"])
        #expect(try store.loadTranslations(language: "en", modelID: "other").isEmpty)
        let found = try #require(try MediaSidecarStore.discoverResults(for: media, preferredLanguage: "en", preferredTranslationModel: "qwen"))
        #expect(found.sttModel == "cohere" && found.translationModel == "qwen" && found.translations.count == 1)

        // 이 Mac에서 이어 한 구간이 섞이면 예전 이름으로 돌아가고, 옛 파일은 남지 않습니다.
        try store.saveTranscripts(lines + [line(job, 2, worker: nil)])
        #expect(try names(store) == ["stt-cohere-ko.json", "translation-en-worker-muse.json"])
        #expect(try store.loadTranscripts().count == 3)
        try store.deleteTranslationResults(language: "en", modelID: "qwen")
        #expect(try names(store) == ["stt-cohere-ko.json"])
    }

    @Test func otherResultsAreLeftAlone() throws {
        let root = try folder(), job = UUID(), media = root.appending(path: "a.mp4")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MediaSidecarStore(mediaURL: media, jobID: job, sttModel: "cohere", sourceLanguage: "ko")
        let lines = [line(job, 0, worker: nil)]
        func words(_ model: String, _ worker: String?) -> [TranslationSegment] {
            [TranslationSegment(transcriptID: lines[0].id, jobID: job, targetLanguage: "en", modelID: model, text: model,
                                qualityNotes: worker.map { [WorkerNote.text(name: "에어", model: $0)] })]
        }
        try store.saveTranslations(words("gemma", nil), language: "en", modelID: "gemma", transcripts: lines)
        try store.saveTranslations(words("qwen", "gemma"), language: "en", modelID: "qwen", transcripts: lines)
        #expect(try names(store) == ["translation-en-gemma.json", "translation-en-worker-gemma.json"])
        try store.deleteTranslationResults(language: "en", modelID: "qwen")
        #expect(try store.loadTranslations(language: "en", modelID: "gemma").map(\.text) == ["gemma"])
    }
}
