import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 여러 프로젝트를 오가며 편집·재생 위치·기록·채팅이 섞이지 않는지, 다시 켜도 이어지는지 실제 앱 모델로 봅니다.
@main struct EditProjects {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    let env = ProcessInfo.processInfo.environment
    guard let phase = env["PROJECT_PHASE"] else { return try parent(URL(filePath: CommandLine.arguments[1])) }
    _ = NSApplication.shared
    let folder = URL(filePath: env["PROJECT_MEDIA"]!)
    let a = folder.appending(path: "a.mp4"), b = folder.appending(path: "b.mp4")
    let app = AppModel(autoloadLastVideo: false)
    let library = EditProjectLibrary.shared
    if phase == "restart" { return try await restart(app, a) }

    // 예전 버전이 영상 옆에 저장해 둔 편집은 그대로 이어집니다.
    app.mediaURL = a
    app.syncEditor()
    let old = app.editor.project.id
    check(1, app.editor.project.title == "예전 편집" && app.editor.project.clips[0].sourceEnd == 6)
    check(2, library.projects.map(\.id) == [old] && !library.store.manages(library.projects[0]))
    app.editor.aiEditPreference.mode = .customEndpoint
    app.editor.aiEditPreference.customEndpoint = "http://127.0.0.1:9/v1"
    app.editor.aiEditPreference.customModel = "none"
    app.editor.editChat.speakReplies = false
    app.editor.editChat.proactive = false
    app.editor.editChat.attach(app.editor)
    try await ask("2초로 이동해줘", app)
    try await ask("이 영상은 쇼츠용이라고 기억해 줘", app)
    let oldChat = app.editor.editChat.record.id
    app.editor.seek(to: 3)
    app.editor.mutateProject { $0.clips[0].sourceEnd = 5 }

    // 같은 영상으로 새 프로젝트. 저장 대기(0.5초) 중이어도 먼저 저장됩니다.
    let first = app.editor
    try await go(.newFromVideo(a), app)
    let second = app.editor.project.id
    check(3, app.editor !== first && second != old && first.isRetired)
    check(4, try saved(old).clips[0].sourceEnd == 5 && abs(library.record(old)!.playhead - 3) < 0.1)
    check(5, app.editor.project.clips.count == 1 && app.editor.project.clips[0].sourceEnd > 6 && !app.editor.canUndo && app.editor.currentTime == 0)
    app.editor.editChat.attach(app.editor)
    check(6, app.editor.editChat.messages.isEmpty && app.editor.editChat.memories.isEmpty && app.editor.editChat.record.id != oldChat)

    // 이전 편집기에서 늦게 끝난 작업은 어느 프로젝트에도 닿지 않습니다.
    let before = app.editor.project
    first.mutateProject { $0.title = "늦은 결과" }
    first.rebuildPreviewComposition(resumeAt: 0, autoPlay: true)
    AppModel.flushEditorSaves()
    try await Task.sleep(for: .milliseconds(700))
    check(7, app.editor.project.title == before.title && first.player.currentItem == nil)
    check(8, try saved(old).title == "예전 편집")

    app.editor.mutateProject {
      $0.subtitleTracks = [EditableSubtitleTrack(name: "둘째", cues: [.init(startTime: 1, endTime: 2, text: "둘째 자막")])]
      $0.bgmTrack = AudioBGMTrack(sourcePath: b.path, displayName: "음악", sourceDuration: 12, timelineStart: 0, volume: 0.4)
    }
    app.editor.seek(to: 7)
    try await go(.project(old), app)
    check(9, app.editor.project.id == old && app.editor.project.bgmTrack == nil && app.editor.project.totalCueCount == 0)
    check(10, abs(app.editor.currentTime - 3) < 0.1)
    app.editor.editChat.attach(app.editor)
    check(11, app.editor.editChat.record.id == oldChat && app.editor.editChat.messages.count == 4 && app.editor.editChat.memories.count == 1)
    let history = try await app.editor.editHistory()
    check(12, history.allSatisfy { $0.projectID == old && $0.cueCount == 0 } && history.count >= 2)
    try await go(.project(second), app)
    check(13, app.editor.project.totalCueCount == 1 && app.editor.project.bgmTrack != nil && abs(app.editor.currentTime - 7) < 0.1)

    // 영상 없는 빈 프로젝트. 첫 영상을 넣어도 그 영상의 기존 편집 파일을 덮지 않습니다.
    let sidecar = MediaSidecarStore.directoryURL(for: a).appending(path: "edit-project.json")
    let kept = try Data(contentsOf: sidecar)
    try await go(.blank, app)
    let blank = app.editor.project.id
    check(14, app.editor.project.clips.isEmpty && library.record(blank)?.clipCount == 0)
    app.syncEditor()
    check(15, app.editor.project.id == blank)
    app.editor.addClips([a])
    for _ in 0..<100 where app.editor.project.clips.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    try await app.editor.finishSaving()
    check(16, try library.record(blank)?.clipCount == 1 && Data(contentsOf: sidecar) == kept)

    // 이름, 복제, 삭제와 되살리기.
    app.renameProject(blank, to: "  여행  ")
    try await app.editor.finishSaving()
    check(17, try library.record(blank)?.title == "여행" && saved(blank).title == "여행")
    app.renameProject(old, to: "첫 편집")
    for _ in 0..<50 where library.record(old)?.title != "첫 편집" { try await Task.sleep(for: .milliseconds(20)) }
    check(18, try saved(old).title == "첫 편집" && saved(old).clips[0].sourceEnd == 5)
    let copy = await app.duplicateProject(second)!
    check(19, try app.editor.project.id == blank && saved(copy).totalCueCount == 1 && copy != second)
    await app.deleteProject(blank)
    check(20, try app.editor.project.id != blank && library.record(blank)?.deletedAt != nil && saved(blank).title == "여행")
    library.setDeleted(blank, false)
    try await go(.project(blank), app)
    check(21, app.editor.project.title == "여행" && app.editor.project.clips.count == 1)

    // 돌고 있는 작업이 있으면 먼저 묻고, 취소하면 그대로 둡니다.
    app.editor.isExporting = true
    app.requestProject(.project(second))
    check(22, app.pendingProjectTarget == .project(second) && app.editor.project.id == blank)
    app.keepCurrentProject()
    check(23, app.pendingProjectTarget == nil && app.editor.project.id == blank && !app.isSwitchingProject)
    app.editor.isExporting = false

    // 깨진 프로젝트는 열지 않고 지금 프로젝트에 머뭅니다. 저장에 실패해도 바꾸지 않습니다.
    let bad = library.record(copy)!.fileURL
    try Data("깨짐".utf8).write(to: bad)
    app.requestProject(.project(copy))
    try await settle(app)
    check(24, app.projectProblem != nil && app.editor.project.id == blank && !app.editor.isRetired)
    app.projectProblem = nil
    let home = library.record(blank)!.fileURL.deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
    app.editor.mutateProject { $0.title = "아직 못 쓴 편집" }
    app.requestProject(.project(second))
    try await settle(app)
    check(25, app.projectProblem?.unsavedTarget == .project(second) && app.editor.project.title == "아직 못 쓴 편집")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
    app.switchProject(to: .project(second))
    try await settle(app)
    check(26, try app.editor.project.id == second && saved(blank).title == "아직 못 쓴 편집")

    // 다른 영상을 열면 그 영상의 프로젝트로 가고, 돌아오면 그 영상에서 마지막에 쓴 프로젝트가 열립니다.
    app.mediaURL = b
    app.syncEditor()
    check(27, app.editor.project.clips.first?.sourceURL.lastPathComponent == "b.mp4" && app.editor.project.id != second)
    app.mediaURL = a
    app.syncEditor()
    check(28, app.editor.project.id == second)

    // 저장 파일이 밖에서 사라졌다가 같은 자리에 다시 생겨도 한 파일을 두 항목이 가리키지 않습니다.
    app.mediaURL = b
    app.syncEditor()
    try await app.editor.finishSaving()
    let lost = library.record(app.editor.project.id)!
    check(31, abs(lost.duration - 12) < 0.2) // 열자마자 저장해도 임시 길이(1초)가 남지 않습니다.
    app.mediaURL = a
    app.syncEditor()
    try FileManager.default.removeItem(at: lost.fileURL)
    app.mediaURL = b
    app.syncEditor()
    try await app.editor.finishSaving()
    check(30, app.editor.project.id != lost.id && library.projects.filter { $0.file == lost.file }.count == 1)
    app.mediaURL = a
    app.syncEditor()

    if let shot = env["PROJECT_SHOT"] {
      try await snapshot(EditProjectsSheet(model: app), size: .init(width: 560, height: 520), to: shot + "-list.png")
      app.playerMode = .editing
      try await snapshot(VideoEditorWorkspaceView().environment(app).environment(LocalizationManager.shared).environment(ThemeManager.shared),
                         size: .init(width: 1300, height: 760), to: shot + "-editor.png")
    }

    let window = AppModel(autoloadLastVideo: false)
    window.requestProject(.project(second))
    try await settle(window)
    check(29, window.projectProblem != nil && window.editor.projectFile == nil)
    try await go(.project(old), app)
    app.editor.seek(to: 2)
    app.editor.mutateProject { $0.clips[0].volume = 0.5 }
    AppModel.flushEditorSaves()
    print("switched")
    exit(0)
  }

  @MainActor static func restart(_ app: AppModel, _ media: URL) async throws {
    // 앱이 켜질 때처럼 마지막 영상이 복원된 상태입니다.
    app.restoresLastProject = true
    app.mediaURL = media
    app.syncEditor()
    let project = app.editor.project
    check(40, project.title == "첫 편집" && project.clips[0].sourceEnd == 5 && project.clips[0].volume == 0.5)
    check(41, abs(app.editor.currentTime - 2) < 0.1)
    check(42, try await app.editor.editHistory().last?.projectID == project.id)
    check(43, EditProjectLibrary.shared.projects.count == 5)
    // 영상이 없어도 마지막 프로젝트가 열립니다.
    let empty = AppModel(autoloadLastVideo: false)
    empty.restoresLastProject = true
    app.closePlayerWindow()
    empty.syncEditor()
    check(44, empty.editor.project.id == project.id)
    print("restarted")
    exit(0)
  }

  @MainActor static func ask(_ text: String, _ app: AppModel) async throws {
    let chat = app.editor.editChat
    chat.draft = text
    chat.submit(app.editor, app: app)
    for _ in 0..<200 where chat.busy { try await Task.sleep(for: .milliseconds(20)) }
  }

  @MainActor static func go(_ target: EditProjectTarget, _ app: AppModel) async throws {
    app.requestProject(target)
    try await settle(app)
    if let problem = app.projectProblem { print("전환 실패", problem.message); exit(99) }
    if let waiting = app.pendingProjectTarget { print("작업 때문에 멈춤", waiting, app.editor.runningJobs); exit(98) }
  }

  @MainActor static func settle(_ app: AppModel) async throws {
    for _ in 0..<500 where app.isSwitchingProject { try await Task.sleep(for: .milliseconds(20)) }
  }

  @MainActor static func saved(_ id: UUID) throws -> VideoEditProject {
    try EditProjectLibrary.shared.store.load(EditProjectLibrary.shared.record(id)!)
  }

  @MainActor static func snapshot(_ view: some View, size: CGSize, to path: String) async throws {
    let window = NSWindow(contentRect: .init(origin: .init(x: -4000, y: 0), size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
    window.orderBack(nil)
    try await Task.sleep(for: .seconds(2))
    let content = window.contentView!
    let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
    content.cacheDisplay(in: content.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: path))
    window.orderOut(nil)
  }

  static func check(_ n: Int32, _ ok: Bool) { if !ok { print("FAILED", n); exit(n) } }

  static func parent(_ source: URL) throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "vr-projects-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let media = dir.appending(path: "a.mp4")
    try fm.copyItem(at: source, to: media)
    try fm.copyItem(at: source, to: dir.appending(path: "b.mp4"))
    let original = try Data(contentsOf: media)
    var clip = VideoClipSegment(sourcePath: media.path, sourceDuration: 12)
    clip.sourceEnd = 6
    let folder = MediaSidecarStore.directoryURL(for: media)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try JSONEncoder().encode(VideoEditProject(title: "예전 편집", clips: [clip])).write(to: folder.appending(path: "edit-project.json"))
    for phase in ["switch", "restart"] {
      let child = Process()
      child.executableURL = Bundle.main.executableURL
      child.arguments = Array(CommandLine.arguments.dropFirst())
      child.environment = ProcessInfo.processInfo.environment.merging(
        ["PROJECT_PHASE": phase, "PROJECT_MEDIA": dir.path, "VIDEOLINGO_PROJECTS_DIR": dir.appending(path: "Projects").path]) { $1 }
      try child.run()
      child.waitUntilExit()
      if child.terminationStatus != 0 { print(phase, "failed", child.terminationStatus); exit(1) }
    }
    check(50, try Data(contentsOf: media) == original)
    print("edit projects ok")
  }
}
