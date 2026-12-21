import Foundation
import Vision
import VideoLingoCore

/// 이름으로 위키데이터·위키백과의 공개 인물 정보를 찾습니다. 밖으로 나가는 것은 검색어(이름)뿐이고, 얼굴 사진은 보내지 않습니다.
enum PersonLookupService {
    static func search(_ query: String) async throws -> [PersonLookup.Match] {
        async let direct = get("www.wikidata.org", ["action": "wbsearchentities", "language": "ko", "uselang": "ko", "type": "item", "limit": "20", "search": query])
        async let wiki = try? get("ko.wikipedia.org", ["action": "query", "generator": "search", "gsrlimit": "10", "prop": "pageprops", "ppprop": "wikibase_item", "gsrsearch": query])
        let ids = Array(Self.ids(try await direct, await wiki).prefix(30))
        guard !ids.isEmpty else { return [] }
        let entities = try await get("www.wikidata.org", ["action": "wbgetentities", "ids": ids.joined(separator: "|"), "languages": "ko|en",
                                                         "props": "labels|descriptions|aliases|claims|sitelinks", "sitefilter": "kowiki|enwiki"])
        let read = try PersonLookup.matches(entities: entities, order: ids, query: query)
        var matches = Array(read.matches.prefix(12))
        guard !matches.isEmpty else { return [] }
        let titles = matches.compactMap(\.articleTitle)
        async let extracts = titles.isEmpty ? nil : try? get("ko.wikipedia.org", ["action": "query", "prop": "extracts", "exintro": "1", "explaintext": "1", "exsentences": "2",
                                                                                   "exlimit": "max", "titles": titles.joined(separator: "|")])
        let labelIDs = read.labelIDs.prefix(50).joined(separator: "|")
        let labels = labelIDs.isEmpty ? Data(#"{"entities":{}}"#.utf8)
            : (try? await get("www.wikidata.org", ["action": "wbgetentities", "ids": labelIDs, "languages": "ko|en", "props": "labels"])) ?? Data(#"{"entities":{}}"#.utf8)
        matches = try PersonLookup.naming(matches, labels: labels)
        if let extracts = await extracts { matches = PersonLookup.adding(extracts: extracts, to: matches) }
        try Task.checkCancellation()
        return matches
    }

    private static func ids(_ wikidata: Data, _ wikipedia: Data?) -> [String] {
        (try? PersonLookup.searchIDs(wikidata: wikidata, wikipedia: wikipedia)) ?? []
    }

    static func imageURL(_ file: String?) -> URL? {
        guard let file, !file.isEmpty else { return nil }
        return URL(string: "https://commons.wikimedia.org/wiki/Special:FilePath")?.appending(path: file).appending(queryItems: [.init(name: "width", value: "120")])
    }

    private static func get(_ host: String, _ parameters: [String: String]) async throws -> Data {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/w/api.php"
        parts.queryItems = (parameters.merging(["format": "json", "formatversion": host.hasPrefix("ko.") ? "2" : "1"]) { a, _ in a }).sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("VideoEditorPersonLookup/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// 그 사람이 나오는 화면의 자막·이름표를 기기 안에서 읽어 이름 후보를 만듭니다.
    static func hints(for person: RecognizedPerson) async -> [String] {
        let seen = person.appearances.sorted { $0.duration > $1.duration }.prefix(8)
        guard let first = seen.first else { return [] }
        let frames = await withTaskGroup(of: [String].self) { group in
            var waiting = Array(seen)[...]
            var out: [[String]] = []
            func next() {
                guard let s = waiting.popFirst() else { return }
                group.addTask(priority: .utility) { await texts(s.sourcePath, at: (s.startTime + s.endTime) / 2) }
            }
            for _ in 0..<3 { next() }
            while let lines = await group.next() { out.append(lines); if !Task.isCancelled { next() } }
            return out
        }
        return PersonLookup.nameHints(frames: frames, title: URL(filePath: first.sourcePath).deletingPathExtension().lastPathComponent)
    }

    private static func texts(_ path: String, at seconds: TimeInterval) async -> [String] {
        guard !Task.isCancelled, let image = await PersonRecognitionService.frame(url: URL(filePath: path), at: seconds) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.3 }.map(\.string)
    }
}
