import SwiftUI
import VideoLingoCore
@testable import VAutoLang

/// Arguments: video, blank image, optionally a matching portrait and a two-face photo.
@main struct PhotoChatCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let app = AppModel(autoloadLastVideo: false)
        let editor = app.editor
        defer { editor.teardown() }
        let chat = editor.editChat
        let args = CommandLine.arguments
        let clip = VideoClipSegment(sourcePath: args[1], sourceDuration: 5)
        editor.project = VideoEditProject(clips: [clip])
        editor.duration = 5
        chat.startNewChat(editor, app: app, isPrivate: true)
        let original = editor.project
        func check(_ value: Bool, _ code: Int32) {
            if !value { print("FAILED", code, chat.messages.last?.text ?? ""); exit(code) }
        }
        func waitForChat() async throws {
            for _ in 0..<1200 where chat.busy { try await Task.sleep(for: .milliseconds(50)) }
            check(!chat.busy && editor.project == original, 1)
        }
        chat.draft = "기능 위키 노이즈"
        chat.submit(editor, app: app)
        check(chat.messages.last?.text.contains("음성 보정") == true && !chat.busy && editor.project == original, 15)
        chat.searchPhoto(.file(URL(filePath: args[2])), editor: editor)
        try await waitForChat()
        check(chat.messages.last?.text.contains("얼굴") == true && editor.completedPersonScans == 0, 2)
        chat.searchPhoto(.clipboard(Data([1, 2, 3])), editor: editor)
        try await waitForChat()
        check(chat.messages.last?.text.contains("사진") == true, 3)
        let backend = await PersonRecognitionService.shared.activeBackendName()
        let sample = FaceSample(sourcePath: "", sourceDuration: 1, timestamp: 0, embedding: [1, 0])
        let reference = PersonRecognitionService.Reference(sample: sample, backend: backend)
        func candidate(_ name: String, _ vector: [Float]) -> RecognizedPerson {
            var person = RecognizedPerson(name: name, colorHex: "#FFFFFF", appearances: [
                .init(sourcePath: args[1], sourceDuration: 5, startTime: 1, endTime: 3)
            ], centroidEmbedding: vector)
            person.faceBackend = backend
            return person
        }
        let a = candidate("A", [1,0]), b = candidate("B", [0.95,0.31]), c = candidate("C", [0,1])
        var voice = a
        voice.id = UUID()
        voice.recognitionKind = .voice
        editor.recognizedPeople = [b, c, voice, a]
        chat.searchPhoto(nil, selected: reference, editor: editor)
        try await waitForChat()
        check(chat.messages.last?.people.map(\.id) == [a.id,b.id], 4)
        check(chat.messages.last?.people.first?.spans.first?.start == 1, 5)
        editor.recognizedPeople = [c]
        chat.searchPhoto(nil, selected: reference, editor: editor)
        try await waitForChat()
        check(chat.messages.last?.people.isEmpty == true, 6)
        editor.recognizedPeople = []
        if args.count > 4 && !args[3].hasPrefix("-") {
            chat.searchPhoto(.file(URL(filePath: args[3])), editor: editor)
            try await waitForChat()
            print(chat.messages.last?.text ?? "")
            check(chat.messages.last?.people.count == 1 && editor.completedPersonScans == 1, 7)
            chat.searchPhoto(.clipboard(try Data(contentsOf: URL(filePath: args[4]))), editor: editor)
            try await waitForChat()
            check(chat.photoFaces.count == 2, 8)
            chat.searchPhoto(nil, selected: chat.photoFaces[1], editor: editor)
            try await waitForChat()
            check(chat.messages.last?.people.count == 1 && editor.completedPersonScans == 1, 9)
        }
        let result = Data(#"{"responses":[{"webDetection":{"webEntities":[{"description":"박지민"},{"description":"없는 이름"}],"pagesWithMatchingImages":[{"pageTitle":"<b>Grace Hopper</b> - archive"}]}}]}"#.utf8)
        let hits = try PersonWebSearch.parse(result, candidates: ["Grace Hopper", "김민수", "박지민", "지민"])
        check(hits == ["Grace Hopper", "박지민"], 10)
        do {
            _ = try PersonWebSearch.parse(Data(#"{"responses":[{"error":{"code":403}}]}"#.utf8), candidates: ["김민수"])
            check(false, 11)
        } catch {}
        if args.count > 4 && !args[3].hasPrefix("-") {
            let scans = editor.completedPersonScans
            for request in ["하일라이트 영상 만들어", "2초 하이라이트 만들어줘"] {
                chat.draft = request
                chat.submit(editor, app: app)
                for _ in 0..<1200 where chat.busy { try await Task.sleep(for: .milliseconds(50)) }
                print(chat.messages.last?.text ?? "")
                check(!chat.busy && editor.completedPersonScans == scans && editor.pendingAIPlan?.summary.contains("하이라이트") == true, 12)
                check(editor.project.clips == original.clips, 13)
            }
            chat.draft = "적용"
            chat.submit(editor, app: app)
            check(editor.pendingAIPlan == nil && abs(editor.project.totalDuration - 2) < 0.1, 14)
            print("PASS highlight chat → timeline")
        }
        print("PASS PhotoChat")
    }
}
