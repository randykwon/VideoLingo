import Foundation
import Testing
@testable import VideoLingoCore

@Test func cohereModelIsFoundOnlyWhenComplete() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = CohereSTTModel.folder(models: root.appending(path: "Models"))
    #expect(folder.path.hasSuffix("ManagedModels/cohere-transcribe-2.0-8bit"))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for file in CohereSTTModel.files { try Data("{}".utf8).write(to: folder.appending(path: file)) }
    // 받다 만 가중치는 설치된 것이 아닙니다.
    #expect(!CohereSTTModel.isInstalled(at: folder))
    let weights = try FileHandle(forWritingTo: folder.appending(path: CohereSTTModel.weightsFile))
    try weights.truncate(atOffset: UInt64(CohereSTTModel.weightsBytes)) // 빈 구멍 파일이라 자리를 차지하지 않습니다.
    try weights.close()
    #expect(CohereSTTModel.isInstalled(at: folder))
    // 모델 폴더를 옮길 때 토크나이저까지 함께 옮깁니다.
    #expect(ModelFolderMove.items(in: folder.deletingLastPathComponent()).count == CohereSTTModel.files.count)
    try FileManager.default.removeItem(at: folder.appending(path: "tokenizer.json"))
    #expect(!CohereSTTModel.isInstalled(at: folder))
}

@Test func cohereLanguagesAndSentences() {
    #expect(CohereSTTModel.language(nil) == "auto" && CohereSTTModel.language("") == "auto")
    #expect(CohereSTTModel.language("ko") == "ko" && CohereSTTModel.language("zh-Hans") == "zh" && CohereSTTModel.language("ru") == nil)
    let words = [SpokenWord("안녕하세요.", 0, 1), .init("오늘은", 1.1, 1.5), .init("시장에", 1.6, 2), .init("갑니다", 3.5, 4), .init("J.", 4.1, 4.3), .init("박", 4.4, 4.6)]
    #expect(CohereSTTModel.sentences(words).map { $0.map(\.text).joined(separator: " ") } == ["안녕하세요.", "오늘은 시장에", "갑니다 J. 박"])
    let long = (0..<40).map { SpokenWord("말", Double($0) * 0.5, Double($0) * 0.5 + 0.5) }
    #expect(CohereSTTModel.sentences(long).allSatisfy { $0.last!.end - $0[0].start <= 12 } && CohereSTTModel.sentences(long).flatMap { $0 } == long)
}

@Test func cohereChoiceSurvivesSaving() throws {
    var options = ProcessingOptions()
    options.sttEngine = .cohere
    #expect(try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options)).effectiveSTTEngine == .cohere)
}
