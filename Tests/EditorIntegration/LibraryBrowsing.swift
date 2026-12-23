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

/// 번역·감상 모드 파일 목록: 500개를 실제 화면에 띄워 정렬, 촘촘한 보기, 키보드·클릭·폴더 이동을 봅니다.
/// 임시 홈에서만 돌며 진짜 라이브러리와 설정은 쓰지 않습니다.
@main struct LibraryBrowsing {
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
    let support = URL.applicationSupportDirectory.path
    guard Bundle.main.bundleIdentifier == nil,
          ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(support.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: "/private/tmp/vr-browse-" + UUID().uuidString, directoryHint: .isDirectory)
    func finish(_ code: Int32) -> Never {
      try? fm.removeItem(at: root)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }

    // 이름순·크기순·날짜순이 모두 다르게 나오도록 만듭니다. 원본 fixture는 복사만 합니다.
    let fixture = URL(filePath: CommandLine.arguments[1])
    let total = 500
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    func file(_ n: Int) -> URL { root.appending(path: n % 2 == 0 ? "짝수" : "홀수").appending(path: n == 5 ? "영상 5 FC2-PPV-5003408 아주 긴 이름의 영상 파일.mp4" : "영상 \(n).mp4") }
    for name in ["짝수", "홀수"] { try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
    for n in 1...total {
      // 499번만 4초짜리 1920×1080 영상이고 나머지는 2초입니다.
      try fm.copyItem(at: n == 499 ? URL(filePath: CommandLine.arguments[2]) : fixture, to: file(n))
      let handle = try FileHandle(forWritingTo: file(n))
      try handle.seekToEnd()
      try handle.write(contentsOf: Data(count: (n * 7919 % 1009) * 16))
      // 자리만 차지하는 빈 구간이라 디스크는 거의 쓰지 않습니다.
      if n == 3 { try handle.truncate(atOffset: 987_600_000) }
      try handle.close()
      try fm.setAttributes([.modificationDate: base + Double(n * 7907 % 1013) * 86_400], ofItemAtPath: file(n).path)
    }
    // 1번은 번역까지, 2번은 STT까지만 된 상태입니다.
    for n in [1, 2] {
      let job = UUID()
      let sidecar = try MediaSidecarStore(mediaURL: file(n), jobID: job, sttModel: "test", sourceLanguage: "ja")
      let line = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 1, text: "はい", language: "ja")
      try sidecar.saveTranscripts([line])
      if n == 1 {
        try sidecar.saveTranslations([.init(transcriptID: line.id, jobID: job, targetLanguage: "ko", modelID: "test", text: "네")],
                                     language: "ko", modelID: "test", transcripts: [line])
      }
    }
    // 앱에서 받은 기록이 있는 파일: 300번이 가장 최근입니다.
    let history = try required(YouTubeDownloadHistoryStore.defaultHistoryFileURL())
    check(history.path.hasPrefix(support), "다운로드 기록도 임시 홈")
    try YouTubeDownloadHistoryStore.save([
      .init(sourceURL: "https://example.com", outputDirectory: root.path, outputFilePath: file(300).path, status: .completed,
            createdAt: .now + 86_000, completedAt: .now + 86_400)
    ], to: history)

    UserDefaults.standard.removePersistentDomain(forName: domain)
    UserDefaults.standard.set([root.path], forKey: "mediaLibraryFolderPaths")
    let library = MediaLibrary.shared
    let model = AppModel(autoloadLastVideo: false)
    model.playerMode = .viewing
    let window = CheckWindow(contentRect: NSRect(x: 40, y: 40, width: 300, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    var playing: String? { model.mediaURL?.deletingPathExtension().lastPathComponent }
    func show() {
      let view = NSHostingView(rootView: PlayerMediaLibraryView().padding(12).environment(model)
        .environment(\.locale, Locale(identifier: "ko")))
      view.sizingOptions = []
      window.contentView = view
      window.setContentSize(NSSize(width: 300, height: 760))
      window.orderFrontRegardless()
      window.makeKey()
    }
    func wait(_ what: String, _ test: () -> Bool) async throws {
      for _ in 0..<100 where !test() { try await Task.sleep(for: .milliseconds(100)) }
      check(test(), what)
    }
    func list() -> NSTableView? { table(in: window.contentView) }
    func visible() -> Int { list().map { $0.rows(in: $0.visibleRect).length } ?? 0 }
    func snapshot(_ name: String) {
      guard let folder = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
            let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
      view.cacheDisplay(in: view.bounds, to: image)
      try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: name + ".png"))
    }
    func press(_ code: UInt16) async throws {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!
      NSApp.postEvent(event, atStart: false)
      try await Task.sleep(for: .milliseconds(180))
    }
    func click(row: Int, count: Int = 1) async throws {
      guard let list = list() else { return }
      let rect = list.rect(ofRow: row)
      let point = list.convert(NSPoint(x: rect.minX + 80, y: rect.midY), to: nil)
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
      }
      // 누르는 동안 목록이 떼는 이벤트를 기다리므로 먼저 큐에 넣어 둡니다.
      NSApp.postEvent(event(.leftMouseUp), atStart: false)
      window.sendEvent(event(.leftMouseDown))
      try await Task.sleep(for: .milliseconds(400))
      print("클릭", row, "선택", list.selectedRow, "응답자", window.firstResponder.map { "\(type(of: $0))" } ?? "-", "재생", playing ?? "-")
    }

    show()
    try await wait("영상 \(total)개 색인") { library.items.count == total && !library.isScanning }
    try await wait("목록에 \(total)줄") { list()?.numberOfRows == total }
    check(library.items.allSatisfy { $0.createdAt != nil && $0.addedAt != nil }, "추가된 날짜·생성일을 색인에서 읽음")
    let media = LibraryMediaInfoStore.shared
    let began = ContinuousClock.now
    func shownItems() -> [MediaLibraryItem] { (1...20).compactMap { n in library.items.first { $0.title == "영상 \(n)" } } }
    let shown = shownItems()
    try await wait("보이는 줄의 길이를 먼저 읽음") { shown.allSatisfy { media.info(for: $0)?.durationText == "0:02" } }
    let known = library.items.filter { media.info(for: $0) != nil }.count
    print("보이는 줄 완료", ContinuousClock.now - began, "그때까지 읽은 파일", known)
    check(known < total, "나머지를 기다리지 않고 보이는 줄부터 표시")
    func status(_ n: Int) -> LibraryResultStatus? { library.items.first { $0.title == "영상 \(n)" }.map { .init($0.resultSummary) } }
    check(status(1) == .translated && status(2) == .transcribed && status(4) == LibraryResultStatus.none, "번역·STT·없음 구분")
    let compact = visible()
    snapshot("viewing-compact")
    UserDefaults.standard.set(false, forKey: "playerLibraryCompact")
    try await Task.sleep(for: .milliseconds(600))
    let detailed = visible()
    snapshot("viewing-detailed")
    window.setContentSize(NSSize(width: 460, height: 760))
    UserDefaults.standard.set(true, forKey: "playerLibraryCompact")
    try await Task.sleep(for: .milliseconds(600))
    snapshot("viewing-wide")
    window.setContentSize(NSSize(width: 300, height: 760))
    print("보이는 줄: 촘촘", compact, "자세히", detailed)
    check(Double(compact) >= Double(detailed) * 1.5, "촘촘한 목록이 1.5배 이상 보임")
    UserDefaults.standard.set(true, forKey: "playerLibraryCompact")
    try await Task.sleep(for: .milliseconds(600))

    try await click(row: 1) // 새 창에 보내는 첫 합성 클릭은 AppKit이 흘려보냅니다.
    try await click(row: 1)
    try await wait("클릭하면 재생: 이름순 둘째는 영상 2") { playing == "영상 2" }
    snapshot("viewing-selected")
    try await press(125)
    snapshot("viewing-playing")
    try await press(126)
    try await press(125); try await press(125)
    check(playing == "영상 2", "화살표는 재생을 바꾸지 않음")
    try await press(36)
    try await wait("↓↓ Return: 영상 4 재생") { playing == "영상 4" }
    try await press(119); try await press(36)
    try await wait("End Return: 영상 500 재생") { playing == "영상 500" }
    try await wait("마지막 줄이 화면에 보임") { list().map { NSMaxRange($0.rows(in: $0.visibleRect)) == total } ?? false }

    func first(_ sort: String, _ name: String) async throws {
      UserDefaults.standard.set(sort, forKey: "playerLibrarySort")
      try await Task.sleep(for: .milliseconds(700))
      try await press(115); try await press(36)
      try await wait("\(sort) 첫 파일은 \(name)") { playing == name }
    }
    for _ in 0..<600 where media.version < 2 { try await Task.sleep(for: .milliseconds(100)) }
    check(library.items.allSatisfy { media.info(for: $0)?.duration != nil }, "영상 \(total)개의 길이를 모두 읽음")
    print("전체 읽기", ContinuousClock.now - began)
    try await first("duration:descending", "영상 499")
    let long = library.items.first { $0.title == "영상 499" }!
    check(media.info(for: long)?.resolutionText == "1920×1080" && media.info(for: long)?.codecText == "H.264", "해상도·코덱")
    let cache = URL.applicationSupportDirectory.appending(path: "VideoLingo/Library/media-info-v1.plist")
    try await wait("읽은 정보 저장") { fm.fileExists(atPath: cache.path) }
    try await Task.sleep(for: .milliseconds(500))
    // 다시 켰을 때: 저장된 정보만으로 바로 보여주고, 크기가 달라진 파일은 예전 값을 쓰지 않습니다.
    let reopened = LibraryMediaInfoStore(cacheFile: cache)
    reopened.update(items: library.items)
    try await wait("다시 켜면 저장된 정보 사용") { reopened.version >= 1 }
    check(library.items.allSatisfy { reopened.info(for: $0) != nil }, "\(total)개 모두 다시 읽지 않음")
    let changed = MediaLibraryItem(videoURL: long.videoURL, rootURL: long.rootURL, size: long.size + 1, modifiedAt: long.modifiedAt, resultSummary: long.resultSummary)
    check(reopened.info(for: changed) == nil, "바뀐 파일은 다시 읽음")
    let all = library.items
    try await first("name:descending", "영상 500")
    try await first("size:descending", all.max { $0.size < $1.size }!.title)
    snapshot("viewing-size")
    try await first("size:ascending", all.min { ($0.size, $0.title.count, $0.title) < ($1.size, $1.title.count, $1.title) }!.title)
    try await first("modified:descending", all.max { $0.modifiedAt! < $1.modifiedAt! }!.title)
    try await first("downloaded:descending", "영상 300")

    // 화면을 새로 만들어도(다시 실행한 것과 같은 상태) 번역 모드에서 같은 정렬이 유지됩니다.
    model.playerMode = .translation
    show()
    try await wait("번역 모드에서도 \(total)줄") { list()?.numberOfRows == total }
    check(UserDefaults.standard.string(forKey: "playerLibrarySort") == "downloaded:descending", "정렬 선택 저장")
    snapshot("translation-downloaded")
    model.playerFolderPath = root.appending(path: "짝수").standardizedFileURL.path
    try await wait("하위 폴더만 보기") { list()?.numberOfRows == total / 2 }
    snapshot("translation-subfolder")
    try await click(row: 0)
    try await click(row: 0)
    try await wait("번역 모드·하위 폴더에서도 최근 다운로드가 첫 줄") { playing == "영상 300" }
    model.playerFolderPath = LibraryFolderPath.parent(of: model.playerFolderPath, in: [root.standardizedFileURL.path])
    try await wait("상위 폴더로 이동") { list()?.numberOfRows == total }

    // 단축키: ⌘F 검색 → ↓ 목록 → Esc 나가기, ⌘↑ 상위 폴더, ⌘L 재생 중인 영상
    func command(_ characters: String, _ code: UInt16) async throws {
      let arrow = code == 126
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: arrow ? [.command, .function, .numericPad] : .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
      check(window.performKeyEquivalent(with: event), "⌘ 단축키 \(code) 받음")
      try await Task.sleep(for: .milliseconds(500))
    }
    UserDefaults.standard.set("name:ascending", forKey: "playerLibrarySort")
    try await Task.sleep(for: .milliseconds(700))
    try await command("f", 3)
    check(window.firstResponder is NSTextView, "⌘F: 검색란에 포커스")
    (window.firstResponder as? NSTextView)?.insertText("영상 49", replacementRange: NSRange(location: NSNotFound, length: 0))
    try await wait("검색 결과 11개") { list()?.numberOfRows == 11 }
    try await press(125)
    check(window.firstResponder is NSTableView && list()?.selectedRow == 0, "검색란에서 ↓: 목록 첫 줄")
    try await press(36)
    try await wait("Return: 영상 49 재생") { playing == "영상 49" }
    try await press(125)
    try await click(row: 1, count: 1); try await click(row: 1, count: 2)
    try await wait("키보드로 고른 줄을 두 번 클릭: 영상 490 재생") { playing == "영상 490" }
    try await press(53)
    check(!(window.firstResponder is NSTableView), "Esc: 목록에서 나가기")
    model.playLibraryVideo(file(301))
    try await Task.sleep(for: .milliseconds(500))
    try await command("l", 37)
    try await wait("⌘L: 검색에 가려진 재생 영상으로 이동") { list().map { $0.numberOfRows == total && $0.rows(in: $0.visibleRect).contains($0.selectedRow) } ?? false }
    model.playerFolderPath = root.appending(path: "홀수").standardizedFileURL.path
    try await wait("하위 폴더") { list()?.numberOfRows == total / 2 }
    try await command("\u{F700}", 126)
    try await wait("⌘↑: 상위 폴더") { list()?.numberOfRows == total }

    // 번역 ↔ 감상 모드를 바꾸면 목록이 새로 만들어집니다. 그때도 재생 중인 영상이 보여야 합니다.
    show()
    try await wait("목록을 새로 열어도 재생 중인 영상이 보임") {
      list().map { $0.numberOfRows == total && $0.selectedRow > 50 && $0.rows(in: $0.visibleRect).contains($0.selectedRow) } ?? false
    }

    // 정렬을 바꾸는 동안 메인 스레드가 멈추지 않는지
    var worst = Duration.zero
    for key in ["name:ascending", "size:descending", "modified:descending", "downloaded:ascending"] {
      UserDefaults.standard.set(key, forKey: "playerLibrarySort")
      for _ in 0..<40 {
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(5))
        worst = max(worst, ContinuousClock.now - start)
      }
    }
    print("정렬 전환 중 메인 스레드 최대 지연", worst)
    check(worst < .milliseconds(250), "정렬을 바꿔도 화면이 멈추지 않음")
    finish(0)
  }

  static func required(_ url: URL?) throws -> URL {
    guard let url else { throw CocoaError(.fileNoSuchFile) }
    return url
  }
}
