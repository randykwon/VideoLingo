import Testing
@testable import VideoLingoCore

@Test func editorPerspectiveOrderingAndVisibility() {
    #expect(EditorPerspective.simple < .standard)
    #expect(EditorPerspective.standard < .pro)
    #expect(EditorPerspective.pro.shows(.simple))
    #expect(EditorPerspective.standard.shows(.standard))
    #expect(!EditorPerspective.standard.shows(.pro))
    #expect(!EditorPerspective.simple.shows(.standard))
}

@Test func editorPerspectiveStoredValueFallsBackToDefault() {
    #expect(EditorPerspective(storedValue: "pro") == .pro)
    #expect(EditorPerspective(storedValue: nil) == EditorPerspective.defaultValue)
    #expect(EditorPerspective(storedValue: "expert") == EditorPerspective.defaultValue)
}

@Test func editorPerspectiveShortcutDigitsAreUnique() {
    #expect(Set(EditorPerspective.allCases.map(\.shortcutDigit)).count == EditorPerspective.allCases.count)
}

@Test func assExporterPutsSimultaneousTracksOnOneLayerSoTheyStack() {
    let ko = EditableSubtitleTrack(name: "KO 번역 자막", language: "ko", isVisible: true,
                                   cues: [EditableSubtitleCue(startTime: 1, endTime: 4, text: "안녕하세요")])
    let ja = EditableSubtitleTrack(name: "원문 STT 자막", language: "ja", isVisible: true,
                                   cues: [EditableSubtitleCue(startTime: 1, endTime: 4, text: "こんにちは")])
    let ass = ASSSubtitleExporter.ass(tracks: [ko, ja])
    let dialogues = ass.split(separator: "\n").filter { $0.hasPrefix("Dialogue:") }
    #expect(dialogues.count == 2)
    #expect(dialogues.allSatisfy { $0.hasPrefix("Dialogue: 0,") })
    // 트랙 순서(번역 먼저)는 유지합니다.
    #expect(dialogues.first?.contains("Track1") == true)
}
