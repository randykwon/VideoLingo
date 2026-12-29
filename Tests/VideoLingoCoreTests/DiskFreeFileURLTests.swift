import Foundation
import Testing
@testable import VideoLingoCore

@Test func diskFreeFileURLMatchesTheStandardizedPath() throws {
    let root = URL(filePath: "/private/tmp/vr-url-" + UUID().uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root.appending(path: "하위 폴더 #1"), withIntermediateDirectories: true)
    // 자모가 풀린 한글, 기호, 점으로 시작하는 이름도 그대로여야 합니다.
    let names = ["영상 1.mp4", "영상 2.mp4".decomposedStringWithCanonicalMapping, "100% #1?.mp4", "a..b.mp4", ".숨김.mp4", "하위 폴더 #1/é;x.mkv"]
    for name in names { try Data().write(to: root.appending(path: name)) }
    var seen = 0
    for case let url as URL in try #require(fm.enumerator(at: root, includingPropertiesForKeys: nil)) {
        #expect(url.diskFreeFileURL.path(percentEncoded: false) == url.standardizedFileURL.path(percentEncoded: false))
        // 이미 정리한 URL은 다시 정리해도, 경로 문자열로 새로 만들어도 같은 값이어야 목록과 재생 화면이 서로를 알아봅니다.
        let clean = url.diskFreeFileURL
        #expect(clean.diskFreeFileURL == clean && clean.standardizedFileURL == clean)
        #expect(URL(filePath: clean.path(percentEncoded: false)).diskFreeFileURL == clean)
        seen += 1
    }
    #expect(seen == names.count + 1)
}

@Test func diskFreeFileURLCleansPathsThatDoNotExist() {
    func clean(_ path: String, _ hint: URL.DirectoryHint = .notDirectory) -> String {
        URL(filePath: path, directoryHint: hint).diskFreeFileURL.path(percentEncoded: false)
    }
    #expect(clean("/Volumes/없는 디스크/a/../b/./c.mp4") == "/Volumes/없는 디스크/b/c.mp4")
    #expect(clean("/private/var/x/c.mp4") == "/var/x/c.mp4")
    #expect(clean("/private/tmpx/c.mp4") == "/private/tmpx/c.mp4")
    #expect(clean("/Volumes/a/폴더", .isDirectory) == "/Volumes/a/폴더/")
    let web = URL(string: "https://example.com/a.mp4")!
    #expect(web.diskFreeFileURL == web)
}
