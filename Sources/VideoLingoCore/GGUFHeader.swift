import Foundation

/// GGUF 파일의 머리말에서 실행 설정을 정하는 데 필요한 것만 읽습니다.
public enum GGUFHeader {
    /// 모델 구조 이름(`general.architecture`)입니다. GGUF가 아니거나 찾지 못하면 nil입니다.
    public static func architecture(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 65536) else { return nil }
        return architecture(in: head)
    }

    static func architecture(in head: Data) -> String? {
        let head = Data(head)
        guard head.starts(with: Data("GGUF".utf8)), let key = head.range(of: Data("general.architecture".utf8)) else { return nil }
        // 이름 뒤에 값의 종류(4바이트, 문자열은 8)와 길이(8바이트)가 옵니다.
        func number(at offset: Int, _ count: Int) -> UInt64? {
            guard offset + count <= head.count else { return nil }
            return head[offset..<offset + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        guard number(at: key.upperBound, 4) == 8, let length = number(at: key.upperBound + 4, 8), (1...64).contains(length) else { return nil }
        let start = key.upperBound + 12
        guard start + Int(length) <= head.count else { return nil }
        return String(data: head[start..<start + Int(length)], encoding: .utf8)
    }

    /// 답하기 전의 ‘생각’을 끌 수 없는 구조입니다. 끄는 대신 짧게 줄여야 짧은 번역에서 빈 답이 나오지 않습니다.
    /// 워커의 같은 목록은 tools/RemoteWorker/qwen4_server.py의 ALWAYS_THINKS입니다.
    public static func alwaysThinks(_ architecture: String?) -> Bool { architecture == "muse-glimmer" }

    /// 엔진이 모델을 몰라서 열지 못했으면 true입니다. 로그에는 지난 실행도 남아 있으므로 마지막 실행만 봅니다.
    public static func engineLacksModel(log: String) -> Bool {
        let last = log.range(of: "llama_server: initializing", options: .backwards).map { log[$0.lowerBound...] } ?? log[...]
        return last.contains("unknown pre-tokenizer type") || last.contains("unknown model architecture")
    }
}
