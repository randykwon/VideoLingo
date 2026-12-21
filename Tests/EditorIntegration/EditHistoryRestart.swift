import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 편집 → 프로세스 종료 → 새 프로세스에서 복원을 실제 편집기 모델로 확인합니다.
@main struct Check {
  @MainActor static func main() async throws {
    let args = CommandLine.arguments
    let source = URL(filePath: args[1])
    guard let phase = ProcessInfo.processInfo.environment["HISTORY_PHASE"] else { return try parent(source) }
    _ = NSApplication.shared
    let media = URL(filePath: ProcessInfo.processInfo.environment["HISTORY_MEDIA"]!)
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    for _ in 0..<100 where abs(editor.project.totalDuration - 12) > 0.2 && phase == "edit" {
      try await Task.sleep(for: .milliseconds(50))
    }

    if phase == "edit" {
      let id = editor.project.clips[0].id
      editor.mutateProject { $0.clips[0].sourceEnd = 8 }
      try await Task.sleep(for: .milliseconds(900))
      editor.mutateProject {
        $0.clips[0].volume = 0.25
        $0.overlayClips = [
          VideoOverlayClip(sourcePath: media.path, displayName: "B", sourceDuration: 12, timelineStart: 1)
        ]
      }
      try await Task.sleep(for: .milliseconds(900))
      // 자동 저장 대기(0.5초) 중에 종료해도 남아야 합니다.
      editor.mutateProject { $0.title = "마지막 편집" }
      AppModel.flushEditorSaves()
      check(10, editor.project.clips[0].id == id)
      print("edited")
      exit(0)
    }

    check(20, editor.project.title == "마지막 편집" && editor.project.overlayClips.count == 1 && !editor.canUndo)
    var entries = try await editor.editHistory()
    for e in entries { print(e.kind.rawValue, e.changes, e.clipCount, e.duration) }
    check(21, entries.map(\.kind) == [.checkpoint, .edit, .edit, .edit])
    check(22, abs(entries[0].duration - 12) < 0.2 && abs(entries[1].duration - 8) < 0.01)

    if let shot = ProcessInfo.processInfo.environment["HISTORY_SHOT"] {
      let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 540, height: 560),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.contentView = NSHostingView(rootView: EditHistorySheet(editor: editor))
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(1.5))
      let view = window.contentView!
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
      view.cacheDisplay(in: view.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: shot))
      window.orderOut(nil)
    }

    try await editor.restoreHistory(entries[1], side: .after)
    check(23, editor.project.clips[0].sourceEnd == 8 && editor.project.clips[0].volume == 1
      && editor.project.overlayClips.isEmpty && editor.project.title != "마지막 편집")
    editor.undo()
    check(24, editor.project.title == "마지막 편집" && editor.project.overlayClips.count == 1)
    try await editor.restoreHistory(entries[0], side: .after)
    check(25, abs(editor.project.totalDuration - 12) < 0.2)
    entries = try await editor.editHistory()
    print(entries.suffix(3).map { "\($0.kind.rawValue) \($0.changes)" })
    check(26, entries.suffix(3).map(\.kind) == [.restore, .undo, .restore])
    let saved = try JSONDecoder().decode(
      VideoEditProject.self, from: Data(contentsOf: editor.projectFileURL(for: media)))
    check(27, EditHistoryStore.sameContent(saved, editor.project))
    print("restored")
    exit(0)
  }

  static func check(_ n: Int32, _ ok: Bool) { if !ok { print("FAILED", n); exit(n) } }

  static func parent(_ source: URL) throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "vr-history-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let media = dir.appending(path: "clip.mp4")
    try fm.copyItem(at: source, to: media)
    let original = try Data(contentsOf: media)
    for phase in ["edit", "restore"] {
      let child = Process()
      child.executableURL = Bundle.main.executableURL
      child.arguments = Array(CommandLine.arguments.dropFirst())
      child.environment = ProcessInfo.processInfo.environment.merging(
        ["HISTORY_PHASE": phase, "HISTORY_MEDIA": media.path]) { $1 }
      try child.run()
      child.waitUntilExit()
      if child.terminationStatus != 0 { print(phase, "failed", child.terminationStatus); exit(1) }
    }
    check(30, try Data(contentsOf: media) == original)
    print("edit history ok")
  }
}
