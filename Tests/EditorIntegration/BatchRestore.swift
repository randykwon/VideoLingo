import Foundation

@testable import VAutoLang

/// 지난 대량 번역 목록을 디스크 확인 없이 바로 보여 주고, 없어진 영상은 뒤에서 빼는지 봅니다. 설정은 임시 홈에만 씁니다.
@main struct BatchRestore {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment, domain = ProcessInfo.processInfo.processName, defaults = UserDefaults.standard
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home)
    else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let folder = URL.temporaryDirectory.appending(path: "restore-\(UUID())", directoryHint: .isDirectory).standardizedFileURL
    func finish(_ code: Int32) -> Never {
      try? FileManager.default.removeItem(at: folder)
      defaults.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let kept = ["b", "a"].map { folder.appending(path: "\($0).mp4") }
    for url in kept { try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: url) }
    let note = folder.appending(path: "note.txt"), gone = folder.appending(path: "gone.mp4")
    try Data("x".utf8).write(to: note)
    let goneFolder = folder.appending(path: "없는 폴더", directoryHint: .isDirectory)
    defaults.set((kept + [note, gone]).map(\.path), forKey: "batchRememberedVideoPaths")
    defaults.set([folder.path, goneFolder.path], forKey: "batchRecentImportFolders")

    let batch = BatchProcessor.shared
    check(batch.items.count == 4 && batch.isVerifyingRememberedFiles, "시작할 때 디스크를 기다리지 않고 지난 목록을 바로 보여 줌")
    batch.refreshExistingResults()  // 창이 열리면서 설정이 먼저 들어와도 괜찮은지
    for _ in 0..<200 where batch.isVerifyingRememberedFiles || batch.isCheckingExistingResults { try await Task.sleep(for: .milliseconds(50)) }
    check(batch.items.map(\.url.lastPathComponent) == ["a.mp4", "b.mp4"], "없어진 영상과 영상이 아닌 파일은 확인 뒤 빠짐")
    check(batch.items.allSatisfy { if case .notFound = $0.existingResult { true } else { false } }, "남은 영상은 번역 기록까지 확인함")
    check(batch.recentImportFolders.map(\.lastPathComponent) == [folder.lastPathComponent], "없어진 폴더도 빠짐")
    check(defaults.stringArray(forKey: "batchRememberedVideoPaths")?.count == 2, "정리한 목록을 저장함")
    finish(0)
  }
}
