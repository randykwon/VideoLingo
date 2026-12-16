import Foundation

/// Public single-file GGUF weights. Store the exact revision and digest for repeatable downloads.
public struct HubGGUF: Codable, Identifiable, Sendable, Equatable {
    public let repository: String
    public let revision: String
    public let path: String
    public let bytes: Int64
    public let sha256: String
    public var id: String { "hf-" + sha256 }
    public var filename: String { (path as NSString).lastPathComponent }

    public var isValid: Bool {
        let lower = filename.lowercased()
        return HuggingFaceGGUF.isRepository(repository)
            && revision.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil
            && sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
            && bytes > 0 && lower.hasSuffix(".gguf")
            && !lower.contains("mmproj") && !lower.contains("imatrix")
            && lower.range(of: #"-[0-9]+-of-[0-9]+\.gguf$"#, options: .regularExpression) == nil
            && !path.contains("\\") && !path.contains("%")
            && path.rangeOfCharacter(from: .controlCharacters) == nil
            && path.components(separatedBy: "/").allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public var model: ManagedRuntimeModel {
        ManagedRuntimeModel(
            id: id, name: String(filename.dropLast(5)), role: .translation,
            repository: repository, revision: revision, filename: id + ".gguf",
            bytes: bytes, sha256: sha256, note: repository,
            badge: "Hugging Face", remotePath: path
        )
    }
}

public enum HuggingFaceGGUF {
    private static let api = URL(string: "https://huggingface.co/api/models")!

    static func isRepository(_ value: String) -> Bool {
        let parts = value.components(separatedBy: "/")
        return parts.count == 2 && parts.allSatisfy {
            $0.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,95}$"#, options: .regularExpression) != nil
                && !$0.contains("..") && !$0.hasSuffix(".") && !$0.hasSuffix("-")
        }
    }

    /// A repository ID or its model page opens the file picker directly.
    public static func repositoryID(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if isRepository(text) { return text }
        guard let url = URL(string: text), url.scheme == "https", url.host == "huggingface.co",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2 || (parts.count == 4 && parts.suffix(2) == ["tree", "main"]) else { return nil }
        let id = parts.prefix(2).joined(separator: "/")
        return isRepository(id) ? id : nil
    }

    public static func search(_ query: String, newest: Bool) async throws -> [String] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = repositoryID(text) { return [id] }
        guard !text.contains("://") else {
            throw VideoLingoError.modelUnavailable("Hugging Face 저장소 주소 또는 작성자/모델명을 입력하세요.")
        }
        let url = api.appending(queryItems: [
            URLQueryItem(name: "search", value: text),
            URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "sort", value: newest ? "lastModified" : "downloads"),
            URLQueryItem(name: "direction", value: "-1"),
            URLQueryItem(name: "limit", value: "40")
        ])
        struct Item: Decodable { let id: String }
        let data = try await fetch(url)
        return try JSONDecoder().decode([Item].self, from: data).map(\.id).filter(isRepository)
    }

    public static func files(in repository: String) async throws -> [HubGGUF] {
        guard isRepository(repository) else {
            throw VideoLingoError.modelUnavailable("저장소 이름을 확인하세요.")
        }
        let url = api.appending(path: repository).appending(queryItems: [URLQueryItem(name: "blobs", value: "true")])
        return try parseFiles(try await fetch(url))
    }

    static func parseFiles(_ data: Data) throws -> [HubGGUF] {
        struct Metadata: Decodable {
            struct File: Decodable {
                struct LFS: Decodable { let sha256: String; let size: Int64 }
                let rfilename: String
                let lfs: LFS?
            }
            let id: String
            let sha: String
            let siblings: [File]
            let gated: Bool
            enum CodingKeys: String, CodingKey { case id, sha, siblings, gated }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                sha = try c.decode(String.self, forKey: .sha)
                siblings = try c.decode([File].self, forKey: .siblings)
                // Gated repositories can report "manual" or "auto" instead of true.
                gated = c.contains(.gated) && (try? c.decode(Bool.self, forKey: .gated)) != false
            }
        }
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard !metadata.gated else {
            throw VideoLingoError.modelUnavailable("접근 승인이 필요한 저장소입니다. 사용 권한을 받은 후 로컬 GGUF 추가를 이용하세요.")
        }
        var seen = Set<String>()
        return metadata.siblings.compactMap { item -> HubGGUF? in
            guard let lfs = item.lfs else { return nil }
            let file = HubGGUF(repository: metadata.id, revision: metadata.sha, path: item.rfilename,
                               bytes: lfs.size, sha256: lfs.sha256.lowercased())
            return file.isValid && seen.insert(file.id).inserted ? file : nil
        }.sorted { $0.bytes < $1.bytes }
    }

    private static func fetch(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = switch status {
            case 401, 403, 404: "공개 저장소를 찾을 수 없습니다. 주소와 접근 권한을 확인하세요."
            case 429: "검색 요청이 많습니다. 잠시 후 다시 시도하세요."
            default: "Hugging Face 연결 오류 (HTTP \(status))"
            }
            throw VideoLingoError.modelUnavailable(message)
        }
        return data
    }
}
