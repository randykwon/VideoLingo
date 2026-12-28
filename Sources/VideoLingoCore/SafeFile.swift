import CryptoKit
import Foundation

/// 사용자의 파일을 잃지 않게 쓰고 읽습니다.
public enum SafeFile {
    /// 다 만들어질 때까지 쓸 숨김 파일입니다. 같은 폴더에 두어 바꿔 넣을 때 다시 복사하지 않습니다.
    public static func staging(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(destination.pathExtension)")
    }

    /// 다 만든 파일을 제자리에 넣습니다. 그 자리에 있던 파일은 이때 비로소 바뀝니다.
    public static func commit(_ staged: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
    }

    public static func isSame(_ a: URL, _ b: URL) -> Bool {
        if a.resolvingSymlinksInPath().standardizedFileURL == b.resolvingSymlinksInPath().standardizedFileURL { return true }
        // 대소문자나 한글 자모 표기만 다른 이름도 같은 파일일 수 있습니다.
        guard let x = try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let y = try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else { return false }
        return x.isEqual(y)
    }

    /// 저장해 둔 목록을 읽습니다. 읽을 수 없으면 다음 저장이 덮어쓰지 않게 옆에 사본을 남기고 nil을 돌려줍니다.
    public static func load<T: Decodable>(_ type: T.Type, from file: URL, decoder: JSONDecoder = JSONDecoder()) -> T? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        if let value = try? decoder.decode(type, from: data) { return value }
        guard !data.isEmpty else { return nil }
        // 이름을 내용으로 정해, 같은 파일을 여러 번 읽어도 사본은 하나만 남습니다.
        let mark = SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
        let name = file.deletingPathExtension().lastPathComponent + "-unreadable-" + mark
        try? FileManager.default.copyItem(at: file, to: file.deletingLastPathComponent().appending(path: name).appendingPathExtension(file.pathExtension))
        return nil
    }
}
