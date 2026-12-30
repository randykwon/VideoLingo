import Foundation

/// 다 만든 더빙 영상을 사용자가 볼 수 있는 자리에 놓습니다.
public enum DubbedFile {
    /// `영상.mp4` → `영상.dubbed-ko.mp4`. 이름만 보고 더빙 영상인지 알 수 있어야 다시 번역 목록에 넣지 않습니다.
    public static func name(for video: URL, language: String, number: Int = 1) -> String {
        let ending = ".dubbed-\(language)\(number > 1 ? " \(number)" : "").mp4"
        var base = video.deletingPathExtension().lastPathComponent
        // 파일 이름은 255바이트까지라 긴 한글 이름은 뒤를 자릅니다.
        while (base + ending).utf8.count > 250, !base.isEmpty { base.removeLast() }
        return base + ending
    }

    public static func isDubbed(_ url: URL) -> Bool {
        url.lastPathComponent.range(of: #"\.dubbed-[A-Za-z-]+( \d+)?\.mp4$"#, options: .regularExpression) != nil
    }

    /// 있는 파일은 덮어쓰지 않고 번호를 붙인 자리를 찾습니다.
    public static func freeURL(for video: URL, language: String, in folder: URL) -> URL {
        var number = 1
        while true {
            let url = folder.appending(path: name(for: video, language: language, number: number))
            if !FileManager.default.fileExists(atPath: url.path) { return url }
            number += 1
        }
    }

    /// 옮기거나 복사합니다. 다 쓰기 전에는 숨긴 임시 이름을 쓰므로, 중단해도 원래 파일과 전에 있던 파일은 그대로입니다.
    public static func place(_ source: URL, at destination: URL, moving: Bool, replacing: Bool = false,
                             progress: (Double) -> Void = { _ in }) throws {
        let fm = FileManager.default
        guard source.standardizedFileURL != destination.standardizedFileURL else { return }
        if !replacing, fm.fileExists(atPath: destination.path) { throw CocoaError(.fileWriteFileExists) }
        // 임시 파일이 아니라 고른 폴더를 가리키는 오류를 냅니다.
        let folder = destination.deletingLastPathComponent().path
        guard fm.fileExists(atPath: folder) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: folder]) }
        guard fm.isWritableFile(atPath: folder) else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: destination.path]) }
        // 같은 드라이브면 이름만 바꾸면 됩니다.
        if moving, rename(source.path, destination.path) == 0 { return }
        let partial = destination.deletingLastPathComponent().appending(path: ".videolingo-dubbing-\(UUID().uuidString).partial")
        defer { try? fm.removeItem(at: partial) }
        if clonefile(source.path, partial.path, 0) != 0 { try copy(source, to: partial, progress: progress) }
        try Task.checkCancellation()
        if !replacing, fm.fileExists(atPath: destination.path) { throw CocoaError(.fileWriteFileExists) }
        guard rename(partial.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if moving { try? fm.removeItem(at: source) }
    }

    private static func copy(_ source: URL, to partial: URL, progress: (Double) -> Void) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let total = try input.seekToEnd()
        try input.seek(toOffset: 0)
        // 만들지 못한 까닭(읽기 전용, 없는 폴더)이 그대로 드러나게 합니다.
        try Data().write(to: partial)
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var done: UInt64 = 0
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: 8 << 20), !data.isEmpty else { return false }
            try output.write(contentsOf: data)
            done += UInt64(data.count)
            progress(Double(done) / Double(max(total, 1)))
            return true
        }) {}
        try output.synchronize()
        guard done == total else { throw CocoaError(.fileReadCorruptFile) }
    }

    // MARK: 저장한 자리

    private static func made(_ language: String, _ workspace: URL) -> URL { workspace.appending(path: "dubbed-\(language).mp4") }
    private static func note(_ language: String, _ workspace: URL) -> URL { workspace.appending(path: "dubbed-\(language).saved") }

    public static func remember(_ saved: URL, language: String, workspace: URL) throws {
        try Data(saved.path(percentEncoded: false).utf8).write(to: note(language, workspace), options: .atomic)
    }

    /// 앱 안에 남은 것이 있으면 그것이 최신입니다. 옮긴 자리는 느린 외장 드라이브일 수 있어 있는지 확인하지 않습니다.
    public static func latest(language: String, workspace: URL) -> URL? {
        let made = made(language, workspace)
        if FileManager.default.fileExists(atPath: made.path) { return made }
        guard let path = try? String(contentsOf: note(language, workspace), encoding: .utf8), !path.isEmpty else { return nil }
        return URL(filePath: path)
    }

    /// 만든 영상을 폴더로 옮기고 자리를 적어 둡니다.
    public static func deliver(language: String, video: URL, workspace: URL, to folder: URL, progress: (Double) -> Void = { _ in }) throws -> URL? {
        let made = made(language, workspace)
        guard FileManager.default.fileExists(atPath: made.path) else { return nil }
        let destination = freeURL(for: video, language: language, in: folder)
        try place(made, at: destination, moving: true, progress: progress)
        try remember(destination, language: language, workspace: workspace)
        return destination
    }
}
