import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 모델 폴더 옮기기: 옮긴 뒤 설치 상태와 설정이 이어지고, 다시 기본 위치로 돌아오는지 봅니다. 진짜 모델 폴더와 설정은 쓰지 않습니다.
@main struct ModelFolder {
  @MainActor static func main() async throws {
    let suite = "modelfolder-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
    let base = URL.temporaryDirectory.appending(path: suite), away = URL(filePath: ProcessInfo.processInfo.environment["AWAY"] ?? base.path).appending(path: "away-\(suite)")
    let home = base.appending(path: "home", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    func clean() { for url in [base, away] { try? FileManager.default.removeItem(at: url) }; defaults.removePersistentDomain(forName: suite) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { clean(); exit(1) } }
    let source = base.appending(path: "tiny.gguf")
    try (Data("GGUF".utf8) + Data(repeating: 9, count: 12_000_000)).write(to: source)

    let manager = ManagedRuntimeManager(root: home, defaults: defaults)
    let added = try await manager.importCustomModel(from: source, role: .editing)
    await manager.select(added, for: .editing)
    try await manager.moveModels(to: away)
    check(manager.installed == [added.id] && manager.store.root.path == away.path && manager.selectedEditing == added.id, "옮긴 뒤에도 설치·선택이 그대로")
    check(FileManager.default.fileExists(atPath: away.appending(path: "custom").path) && ModelFolderMove.isLink(home), "새 위치에 있고 옛 위치에는 연결만 남음")
    let old = ManagedRuntimeManager(root: home, defaults: UserDefaults(suiteName: suite + "-old")!)
    check(old.store.root.path == home.path, "설정을 모르는 앱은 옛 위치를 봄")
    let again = ManagedRuntimeManager(root: home, defaults: defaults)
    check(again.store.root.path == away.path && again.installed == [added.id] && !again.usesStandardFolder, "다시 켜도 새 위치를 씀")

    // 드라이브를 뺀 상황: 고른 모델을 잊지 않고 이유를 알려 줍니다.
    let hidden = away.deletingLastPathComponent().appending(path: "hidden-\(suite)")
    try FileManager.default.moveItem(at: away, to: hidden)
    again.refreshInstalled()
    var said = ""
    do { try await again.ensureReady(.editing) } catch { said = error.localizedDescription }
    check(said.contains("드라이브") && again.selectedEditing == added.id, "드라이브가 없으면 이유를 말하고 선택은 유지")
    try FileManager.default.moveItem(at: hidden, to: away)
    again.refreshInstalled()
    check(again.installed == [added.id], "다시 연결하면 그대로 이어짐")
    try await again.moveModels(to: home)
    check(again.usesStandardFolder && !ModelFolderMove.isLink(home) && again.installed == [added.id] && ModelFolderMove.items(in: away).isEmpty, "기본 위치로 되돌아옴")
    clean()
    print("PASS")
    exit(0)
  }
}
