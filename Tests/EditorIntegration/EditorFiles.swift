import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 사용자가 쓰는 앱의 포커스를 뺏지 않고도 클릭과 키를 받는 창입니다.
private final class CheckApp: NSApplication {
  override var isActive: Bool { true }
}

private final class CheckWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
  override var canBecomeKey: Bool { true }
}

/// 편집·생성 모드의 파일 탭: 고르기, V1에 추가, 재생 위치 삽입, 키보드, 삭제 막기, 숨은 단축키를 봅니다.
/// 인자: 영상 파일 여러 개. 임시 홈과 복사본만 씁니다.
@main struct EditorFiles {
  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = CheckApp.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); exit(1) } }
    app.run()
  }

  @MainActor static func table(in view: NSView?) -> NSTableView? {
    guard let view else { return nil }
    if let table = view as? NSTableView { return table }
    for child in view.subviews { if let found = table(in: child) { return found } }
    return nil
  }

  @MainActor static func run() async throws {
    guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: "/private/tmp/vr-files-" + UUID().uuidString, directoryHint: .isDirectory)
    func finish(_ code: Int32) -> Never {
      try? fm.removeItem(at: root)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func wait(_ what: String, _ test: () -> Bool) async throws {
      for _ in 0..<150 where !test() { try await Task.sleep(for: .milliseconds(100)) }
      check(test(), what)
    }

    let sources = CommandLine.arguments.dropFirst().map { URL(filePath: $0) }
    let sub = root.appending(path: "하위")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    var files: [URL] = []
    for n in 1...6 {
      let source = sources[(n - 1) % sources.count]
      let file = (n > 4 ? sub : root).appending(path: "영상 \(n).\(source.pathExtension)")
      try fm.copyItem(at: source, to: file)
      files.append(file)
    }
    UserDefaults.standard.removePersistentDomain(forName: domain)
    UserDefaults.standard.set([root.path], forKey: "mediaLibraryFolderPaths")
    let library = MediaLibrary.shared
    let model = AppModel(autoloadLastVideo: false)
    model.playerMode = .editing
    let editor = model.editor

    let window = CheckWindow(contentRect: NSRect(x: 40, y: 40, width: 300, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.isReleasedWhenClosed = false
    func show(_ view: some View, _ size: NSSize) {
      let host = NSHostingView(rootView: view.environment(model).environment(ThemeManager.shared).environment(\.locale, Locale(identifier: "ko")))
      host.sizingOptions = []
      window.contentView = host
      window.setContentSize(size)
      window.orderFrontRegardless()
      window.makeKey()
    }
    func snapshot(_ name: String) {
      guard let folder = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
            let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
      view.cacheDisplay(in: view.bounds, to: image)
      try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "files-" + name + ".png"))
    }
    func list() -> NSTableView? { table(in: window.contentView) }
    func press(_ code: UInt16) async throws {
      NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!, atStart: false)
      try await Task.sleep(for: .milliseconds(250))
    }
    func click(row: Int, count: Int = 1) async throws {
      guard let list = list() else { return }
      let rect = list.rect(ofRow: row)
      let point = list.convert(NSPoint(x: rect.minX + 80, y: rect.midY), to: nil)
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp), atStart: false)
      window.sendEvent(event(.leftMouseDown))
      // 두 번 클릭으로 인정되는 간격(0.5초) 안에 다음 클릭이 오게 합니다.
      try await Task.sleep(for: .milliseconds(200))
    }
    func command(_ characters: String, _ code: UInt16) -> Bool {
      window.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }
    func names() -> [String] { editor.project.clips.map { URL(filePath: $0.sourcePath).deletingPathExtension().lastPathComponent } }

    // 편집 단축키 감시도 함께 걸어, 목록의 키가 타임라인으로 새지 않는지 봅니다.
    let files6 = PlayerMediaLibraryView(editor: editor).padding(12)
      .modifier(EditorKeyboardMonitorModifier(editor: editor, onFocusInspector: { _ in }))
    show(files6, NSSize(width: 300, height: 760))
    try await wait("파일 6개가 목록에 보임") { library.items.count == 6 && list()?.numberOfRows == 6 }
    try await click(row: 0); try await click(row: 0)
    check(editor.project.clips.isEmpty && model.mediaURL == nil, "한 번 클릭은 고르기만 함")
    check(list()?.selectedRow == 0, "클릭한 줄이 선택됨")
    check(editor.fileListHasFocus, "목록에 포커스")
    if let table = list() {
      let outline = table as? NSOutlineView
      let item = outline.flatMap { view in
        view.item(atRow: 4).flatMap { view.dataSource?.outlineView?(view, pasteboardWriterForItem: $0) }
      } ?? table.dataSource?.tableView?(table, pasteboardWriterForRow: 4)
      let board = NSPasteboard(name: .init("vr-files-" + UUID().uuidString))
      if let item { board.writeObjects([item]) }
      let dragged = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
      check(dragged?.lastPathComponent == files[4].lastPathComponent, "줄을 끌면 그 파일의 주소가 실림")
      board.releaseGlobally()
    }
    try await Task.sleep(for: .seconds(1)) // 앞의 클릭과 이어진 클릭으로 세지 않게 합니다.
    try await click(row: 1); try await click(row: 1, count: 2)
    try await wait("두 번 클릭: 영상 2를 V1에 추가") { names() == ["영상 2"] }
    try await press(125); try await press(36)
    try await wait("↓ Return: 영상 3을 V1 끝에 추가") { names() == ["영상 2", "영상 3"] }
    try await press(51)
    check(names().count == 2, "목록에서 Delete를 눌러도 클립은 그대로")
    check(model.mediaURL == nil, "재생 중인 영상을 바꾸지 않음")
    editor.undo()
    try await wait("⌘Z로 되돌림") { names() == ["영상 2"] }
    try await Task.sleep(for: .seconds(2)) // 되돌린 뒤 미리보기를 다시 만들면 재생 위치가 처음으로 갑니다.
    editor.seek(to: editor.duration / 2)
    try await wait("재생 위치를 가운데로") { editor.currentTime > 0.5 }
    editor.insertFileAtPlayheadV1(files[3])
    try await wait("재생 위치에 삽입: 클립을 나누고 사이에 넣음") { names() == ["영상 2", "영상 4", "영상 2"] }
    editor.insertFileAtPlayheadV1(root.appending(path: "없는 영상.mp4"))
    try await wait("없는 파일은 넣지 않고 알림") { editor.errorMessage != nil }
    check(names().count == 3, "클립 수는 그대로")
    editor.errorMessage = nil
    check(editor.usesSourceFile(files[1]) && editor.usesSourceFile(files[3]) && !editor.usesSourceFile(files[0]), "프로젝트가 쓰는 파일만 삭제 막음")
    editor.selectedClipID = editor.project.clips[1].id
    model.playerFolderPath = sub.standardizedFileURL.path
    try await wait("하위 폴더만 보기") { list()?.numberOfRows == 2 }
    check(command("l", 37), "⌘L 받음")
    try await wait("⌘L: 폴더에 가려진 선택 클립의 파일로 이동") { list()?.numberOfRows == 6 && list()?.selectedRow == 3 }
    check(model.libraryOrder.isEmpty, "감상 모드의 다음 영상 순서를 바꾸지 않음")
    snapshot("list")
    editor.didLeaveScreen()
    try await Task.sleep(for: .milliseconds(400))
    check(!command("l", 37) && !command("f", 3), "숨은 편집 화면은 ⌘L·⌘F를 받지 않음")
    editor.didEnterScreen()

    // 실제 사이드바의 파일 탭
    show(EditorSidebarView(), NSSize(width: 300, height: 760))
    try await Task.sleep(for: .milliseconds(800))
    for x in stride(from: 24, through: 60, by: 12) where list()?.numberOfRows != 6 {
      for y in stride(from: 740, through: 660, by: -8) where list()?.numberOfRows != 6 {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          window.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        try await Task.sleep(for: .milliseconds(150))
      }
    }
    try await wait("사이드바의 파일 탭을 누르면 목록이 나옴") { list()?.numberOfRows == 6 }
    try await Task.sleep(for: .milliseconds(500))
    snapshot("sidebar")
    editor.teardown()
    finish(0)
  }
}
