import CryptoKit
import Darwin
import Foundation

/// 모델 폴더를 다른 위치(외장 드라이브 포함)로 옮깁니다. 새 위치에 복사하고 내용이 같은지 읽어 확인한 뒤에만 원본을 지웁니다.
public enum ModelFolderMove {
    public struct Item: Sendable, Equatable {
        public var path: String
        public var bytes: Int64
    }

    /// 폴더 안의 모델 파일들. 받다 만 파일과 숨김 파일은 뺍니다.
    public static func items(in root: URL) -> [Item] {
        let base = root.resolvingSymlinksInPath()
        guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [Item] = []
        for case let url as URL in walk {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
                  ["gguf", "bin", "verified"].contains(url.pathExtension.lowercased()) || url.deletingLastPathComponent().lastPathComponent == CohereSTTModel.id else { continue }
            let path = url.resolvingSymlinksInPath().pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/")
            out.append(.init(path: path, bytes: Int64(values.fileSize ?? 0)))
        }
        // 확인 기록은 모델 다음에 옮겨야, 도중에 멈춰도 덜 옮긴 모델이 설치된 것으로 보이지 않습니다.
        return out.sorted { ($0.path.hasSuffix(".verified") ? 1 : 0, $0.path) < ($1.path.hasSuffix(".verified") ? 1 : 0, $1.path) }
    }

    /// 외장 드라이브는 '중요한 용도' 여유 공간을 0으로 알려 주기도 하므로 둘 중 큰 값을 씁니다.
    public static func freeSpace(at url: URL) -> Int64? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 { folder.deleteLastPathComponent() }
        guard let v = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) else { return nil }
        let sizes = [v.volumeAvailableCapacity.map(Int64.init), v.volumeAvailableCapacityForImportantUsage].compactMap { $0 }
        return sizes.max()
    }

    /// 옮길 수 없는 이유. 옮길 수 있으면 nil.
    public static func problem(from: URL, to: URL) -> String? {
        let a = from.resolvingSymlinksInPath().standardizedFileURL.path, b = to.resolvingSymlinksInPath().standardizedFileURL.path
        if a == b { return "이미 그 폴더를 쓰고 있습니다." }
        if b.hasPrefix(a + "/") || a.hasPrefix(b + "/") { return "지금 모델 폴더의 안이나 바깥 폴더로는 옮길 수 없습니다. 다른 폴더를 골라 주세요." }
        let parts = to.standardizedFileURL.pathComponents
        if parts.count > 2, parts[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) { return "‘\(parts[2])’ 드라이브가 연결되어 있지 않습니다." }
        do { try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true) } catch { return "폴더를 만들 수 없습니다: \(error.localizedDescription)" }
        let probe = to.appendingPathComponent(".vautolang-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data([1])) else { return "이 폴더에는 쓸 수 없습니다. 읽기 전용인지 확인해 주세요." }
        try? FileManager.default.removeItem(at: probe)
        let need = items(in: from).filter { size(to.appendingPathComponent($0.path)) != $0.bytes }.reduce(0) { $0 + $1.bytes }
        if let free = freeSpace(at: to), free < need + 50_000_000 {
            return "저장 공간이 부족합니다. \(ByteCountFormatter.string(fromByteCount: need, countStyle: .file))가 필요합니다."
        }
        return nil
    }

    private static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// 모두 복사하고 확인합니다. 원본은 그대로 둡니다. 이미 같은 파일이 있으면 다시 쓰지 않고, 다른 내용이면 덮어쓰지 않고 멈춥니다.
    /// 도중에 실패하면 이번에 만든 파일만 지웁니다.
    public static func copy(_ items: [Item], from: URL, to: URL, progress: (Double) -> Void = { _ in }, cancelled: () -> Bool = { false }) throws {
        let total = Double(max(1, items.reduce(0) { $0 + $1.bytes })) * 2
        var done = 0.0
        var made: [URL] = []
        do {
            for item in items {
                let source = from.appendingPathComponent(item.path), target = to.appendingPathComponent(item.path)
                func step(_ n: Int) throws {
                    if cancelled() { throw CancellationError() }
                    done += Double(n)
                    progress(min(1, done / total))
                }
                if FileManager.default.fileExists(atPath: target.path) {
                    guard size(target) == item.bytes, try digest(source, step) == digest(target, step) else {
                        throw VideoLingoError.modelUnavailable("새 위치에 이름은 같고 내용이 다른 파일이 있어 멈췄습니다: \(item.path)")
                    }
                    continue
                }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let partial = target.appendingPathExtension("moving")
                try? FileManager.default.removeItem(at: partial)
                guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                made.append(partial)
                let read = try FileHandle(forReadingFrom: source), write = try FileHandle(forWritingTo: partial)
                defer { try? read.close(); try? write.close() }
                var hash = SHA256()
                // 읽은 조각을 바로 돌려주지 않으면 파일 크기만큼 메모리가 쌓입니다.
                while try autoreleasepool(invoking: {
                    guard let data = try read.read(upToCount: 8 << 20), !data.isEmpty else { return false }
                    hash.update(data: data)
                    try write.write(contentsOf: data)
                    try step(data.count)
                    return true
                }) {}
                try write.synchronize()
                let wanted = hash.finalize()
                guard try digest(partial, step) == Data(wanted) else {
                    throw VideoLingoError.modelUnavailable("복사한 파일이 원본과 다릅니다: \(item.path). 드라이브 상태를 확인해 주세요.")
                }
                try FileManager.default.moveItem(at: partial, to: target)
                made[made.count - 1] = target
            }
        } catch {
            for url in made { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private static func digest(_ url: URL, _ step: (Int) throws -> Void) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // 방금 쓴 내용이 메모리가 아니라 드라이브에서 읽히게 합니다.
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 8 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            try step(data.count)
            return true
        }) {}
        return Data(hash.finalize())
    }

    /// 새 위치에서 확인이 끝난 원본만 지웁니다.
    public static func removeOriginals(_ items: [Item], from: URL, copiedTo: URL) {
        for item in items where size(copiedTo.appendingPathComponent(item.path)) == item.bytes {
            try? FileManager.default.removeItem(at: from.appendingPathComponent(item.path))
        }
    }

    /// 기본 위치를 보는 다른 버전의 앱도 모델을 찾도록, 비어 있는 기본 폴더 자리에 새 위치로 가는 연결을 둡니다.
    @discardableResult
    public static func link(_ standard: URL, to root: URL) -> Bool {
        let fm = FileManager.default
        if isLink(standard) { try? fm.removeItem(at: standard) }
        else if fm.fileExists(atPath: standard.path) {
            // 옮기지 않은 파일이 하나라도 있으면 폴더를 그대로 둡니다.
            guard let left = fm.enumerator(atPath: standard.path)?.allObjects as? [String],
                  left.allSatisfy({ path in
                      var folder: ObjCBool = false
                      _ = fm.fileExists(atPath: standard.appendingPathComponent(path).path, isDirectory: &folder)
                      return folder.boolValue || path.hasSuffix(".DS_Store")
                  }) else { return false }
            try? fm.removeItem(at: standard)
        }
        return (try? fm.createSymbolicLink(at: standard, withDestinationURL: root)) != nil
    }

    public static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
}
