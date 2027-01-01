import Foundation

/// 같은 글을 같은 목소리로 다시 읽은 음성입니다. `line-ab12.wav`의 두 번째 다시 읽기는 `line-ab12-t2.wav`입니다.
/// 전에 만든 파일을 덮어쓰지 않아, 되돌리면 전 음성이 그대로 들립니다.
public enum SpeechTake {
    public static func file(_ base: URL, take: Int) -> URL {
        guard take > 0 else { return base }
        let name = base.deletingPathExtension().lastPathComponent
        return base.deletingLastPathComponent().appending(path: "\(name)-t\(take).\(base.pathExtension)")
    }

    /// `url`이 `base`와 글·목소리·엔진이 같은 음성이면 몇 번째 읽기인지, 아니면 nil입니다.
    public static func take(of url: URL, from base: URL) -> Int? {
        let name = url.deletingPathExtension().lastPathComponent, stem = base.deletingPathExtension().lastPathComponent
        guard url.pathExtension == base.pathExtension, name.hasPrefix(stem) else { return nil }
        if name == stem { return 0 }
        let rest = name.dropFirst(stem.count)
        return rest.hasPrefix("-t") ? Int(rest.dropFirst(2)) : nil
    }

    /// 지금 쓰는 음성 다음의 읽기입니다. 만들다 멈춘 읽기가 있으면 이어서 하고, 다 만들었다가 되돌린 읽기는 건너뜁니다.
    public static func next(for lines: [(base: URL, take: Int)], exists: (URL) -> Bool) -> Int {
        var take = (lines.map(\.take).max() ?? 0) + 1
        while !lines.isEmpty, lines.allSatisfy({ exists(file($0.base, take: take)) }) { take += 1 }
        return take
    }

    /// 음성 서버에 보낼 값입니다. 서버는 0...9만 받고, 높이가 벗어난 줄은 `retry`를 올려 세 가지 가운데 고릅니다.
    public static func seed(take: Int, retry: Int = 0) -> Int { (take * 3 + retry) % 10 }
}

/// 마지막 더빙 영상에 쓴 줄마다의 음성 파일입니다. 일부 화자만 다시 만들 때 나머지 화자의 음성을 그대로 씁니다.
public struct SpeechLedger: Codable, Sendable, Equatable {
    private var files: [String: String] = [:]
    public init() {}

    private static func key(_ line: DubbingLine, _ language: String) -> String { "\(language)|\(line.speaker ?? "")|\(line.text)" }

    public mutating func record(_ file: URL, for line: DubbingLine, language: String) {
        files[Self.key(line, language)] = file.lastPathComponent
    }

    /// 줄마다 쓸 음성 파일입니다.
    /// - Parameters:
    ///   - remaking: 다시 만들 화자입니다. 화자가 없는 줄은 빈 글자이고, nil이면 모두 평소처럼 만듭니다.
    ///   - bases: 지금 설정으로 만들 파일입니다.
    ///   - older: 기록이 없던 때에 만든 음성이 있을 수 있는 자리입니다.
    public func choose(_ lines: [DubbingLine], language: String, remaking: Set<String>?, bases: [URL], older: [URL],
                       exists: (URL) -> Bool) -> [URL] {
        let now = zip(lines, zip(bases, older)).map { line, places -> URL? in
            let saved = files[Self.key(line, language)].map { places.0.deletingLastPathComponent().appending(path: $0) }
            return [saved, places.0, places.1].compactMap(\.self).first(where: exists)
        }
        let again = lines.indices.filter { remaking?.contains(lines[$0].speaker ?? "") == true }
        // 이 영상에는 되돌리기가 없어, 영상으로 합치다 멈춘 읽기도 다시 씁니다.
        let take = (again.compactMap { index in now[index].flatMap { SpeechTake.take(of: $0, from: bases[index]) } }.max() ?? 0) + 1
        return lines.indices.map { index in
            let base = bases[index]
            guard let file = now[index] else { return base }
            let same = SpeechTake.take(of: file, from: base) != nil
            guard let remaking else { return same ? file : base }
            if !remaking.contains(lines[index].speaker ?? "") { return file }
            return same ? SpeechTake.file(base, take: take) : base
        }
    }
}
