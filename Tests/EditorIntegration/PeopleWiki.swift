import AppKit
import AVFoundation
import VideoLingoCore
@testable import VAutoLang

/// 인물 위키: 얼굴 등록 → 클립·목소리 저장 → 문서 만들기 → 합치기·지우기 → 채팅으로 넣기 → 다시 켜도 남기. 인터넷은 쓰지 않습니다.
@main struct PeopleWikiCheck {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    func check(_ value: Bool, _ text: String) { print(value ? "ok  " : "FAIL", text); if !value { exit(1) } }
    let wiki = PeopleWikiManager.shared, bank = FaceBankManager.shared, files = FileManager.default
    check(wiki.folder.path.contains("wiki-home"), "임시 홈")
    await wiki.load()
    check(wiki.isLoaded && !wiki.isLocked && bank.bank.people.isEmpty, "빈 보관함")

    let media = URL(filePath: CommandLine.arguments[1])
    let image = NSImage(size: .init(width: 64, height: 64), flipped: false) { NSColor.systemBlue.setFill(); $0.fill(); return true }
    let jpeg = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .jpeg, properties: [:])!
    let model = await PersonRecognitionService().activeBackendName()
    func refs(_ axis: Int) -> [PersonRecognitionService.Reference] {
      (0..<3).map { n in
        var vector = [Float](repeating: 0, count: 128)
        vector[axis] = 1; vector[100 + n] = 0.1
        return .init(sample: FaceSample(sourcePath: media.path, sourceDuration: 12, timestamp: Double(n), faceArea: 0.1, captureQuality: 0.9, embedding: PersonStoryEngine.l2Normalize(vector), thumbnailJPEGData: jpeg), backend: model)
      }
    }
    let profile = PersonProfile(occupation: "배우", summary: "시험 인물입니다.", source: "https://ko.wikipedia.org/wiki/x")
    let ids = await bank.enroll([.init(name: "김하나", references: refs(0), profile: profile), .init(name: "이두리", references: refs(1)), .init(name: "", references: [])])
    guard ids.count == 3, let hana = ids[0], let duri = ids[1] else { return check(false, "두 사람 등록") }
    check(ids[2] == nil && bank.bank[hana]?.profile?.occupation == "배우", "이름과 얼굴이 없으면 저장하지 않고, 정보는 함께 저장")
    let again = await bank.enroll([.init(name: "다른이름", references: refs(5), person: hana)])
    check(again == [hana] && bank.bank.people.count == 2, "정해 준 사람에게 얼굴 더하기")

    let source = PeopleWiki.Source(id: "abcdefghijk", url: "https://www.youtube.com/watch?v=abcdefghijk", title: "시험 영상", channel: "채널", date: nil, duration: 12)
    func clip(_ start: Double, _ text: String) async -> PeopleWiki.Clip {
      let clip = PeopleWiki.Clip(source: source.id, start: start, end: start + 2, text: text)
      let done = await PeopleCollector.cut(.init(source: source, file: media, start: clip.start, end: clip.end, text: text), video: wiki.video(clip.id), voice: wiki.voice(clip.id))
      check(done, "클립 만들기 \(start)")
      return clip
    }
    let one = await clip(1, "안녕하세요"), two = await clip(5, "반갑습니다"), three = await clip(8, "또 봐요")
    let length = try await AVURLAsset(url: wiki.video(one.id)).load(.duration).seconds
    let sound = try await AVURLAsset(url: wiki.voice(one.id)).loadTracks(withMediaType: .audio).count
    check(abs(length - 2) < 0.2 && sound == 1, "클립은 2초, 목소리 파일도 있음")
    check(await !PeopleCollector.cut(.init(source: source, file: media.appending(path: "none"), start: 0, end: 1, text: ""), video: wiki.video(UUID()), voice: wiki.voice(UUID())), "없는 영상은 실패로 알림")
    await wiki.add([one, two], from: source, to: hana)
    await wiki.add([three], from: source, to: duri)
    wiki.edit(hana, "정보 고침") { $0.aliases = ["하나"]; $0.body = "[[이두리]]와 함께 나옴" }
    await wiki.waitForWrites()
    let page = try String(contentsOf: wiki.pagesFolder.appending(path: "김하나.md"), encoding: .utf8)
    check(page.contains("안녕하세요") && page.contains("배우") && page.contains("[[이두리]]") && page.contains("clips/\(one.id.uuidString).mp4"), "마크다운 문서")
    check(wiki.wiki.together(with: hana).map(\.person) == [duri] && wiki.wiki.person(called: "하나", in: bank.bank)?.id == hana, "함께 나온 사람과 별칭")
    let note = wiki.pagesFolder.appending(path: "내 메모.md")
    try "직접 쓴 글".write(to: note, atomically: true, encoding: .utf8)

    // 편집과 채팅
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 5 { try await Task.sleep(for: .milliseconds(50)) }
    editor.editChat.speakReplies = false
    let before = editor.project.clips.count
    editor.editChat.draft = "인물 위키에서 김하나 영상 넣어줘"
    editor.editChat.submit(editor, app: app)
    for _ in 0..<100 where editor.project.clips.count == before { try await Task.sleep(for: .milliseconds(50)) }
    check(editor.project.clips.contains { $0.sourcePath == wiki.video(one.id).path } , "채팅으로 클립 넣기")
    editor.editChat.draft = "인물 위키 열어줘"
    editor.editChat.submit(editor, app: app)
    check(wiki.request == .open(nil) && wiki.app === app, "채팅으로 위키 열기")

    // 합치기, 지우기, 다시 읽기
    wiki.removeClip(two.id, from: hana)
    await wiki.waitForWrites()
    check(!files.fileExists(atPath: wiki.video(two.id).path) && !files.fileExists(atPath: wiki.voice(two.id).path), "클립을 지우면 파일도 지움")
    let kept = bank.merge([hana, duri])
    for _ in 0..<100 where wiki.wiki.pages.count > 1 { try await Task.sleep(for: .milliseconds(20)) }
    await wiki.waitForWrites()
    check(kept.map { Set(wiki.wiki[$0].clips.map(\.id)) } == [one.id, three.id], "사람을 합치면 클립도 합침")
    let pages = try files.contentsOfDirectory(atPath: wiki.pagesFolder.path).count { $0.hasSuffix(".md") }
    check(pages == 3 && files.fileExists(atPath: note.path), "없어진 사람의 문서만 치우고 직접 쓴 글은 둠")
    let fresh = PeopleWikiManager(bank: FaceBankManager.shared)
    await fresh.load()
    check(fresh.wiki == wiki.wiki, "다시 켜도 그대로")
    bank.remove([kept!])
    for _ in 0..<100 where !wiki.wiki.pages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    await wiki.waitForWrites()
    check(!files.fileExists(atPath: wiki.video(one.id).path) && !files.fileExists(atPath: wiki.voice(three.id).path) && wiki.wiki.sources.isEmpty, "사람을 지우면 영상·목소리·출처도 지움")

    // 못 읽는 파일
    let file = wiki.folder.appending(path: "wiki.json")
    try Data(#"{"version":999}"#.utf8).write(to: file)
    let newer = PeopleWikiManager(bank: FaceBankManager.shared)
    await newer.load()
    check(newer.isLocked && newer.error != nil, "새 버전 파일은 잠그고 건드리지 않음")
    try Data("깨짐".utf8).write(to: file)
    let damaged = PeopleWikiManager(bank: FaceBankManager.shared)
    await damaged.load()
    let backup = try files.contentsOfDirectory(atPath: wiki.folder.path).contains { $0.hasPrefix("wiki-damaged-") }
    check(!damaged.isLocked && damaged.error != nil && backup, "깨진 파일은 남겨 두고 새로 시작")
    exit(0)
  }
}
