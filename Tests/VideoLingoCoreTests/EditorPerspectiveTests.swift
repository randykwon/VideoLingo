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
