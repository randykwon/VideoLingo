import CoreText
import Foundation
import Vision
import VideoLingoCore

/// 이름으로 위키데이터·위키백과의 공개 인물 정보를 찾습니다. 밖으로 나가는 것은 검색어(이름)뿐이고, 얼굴 사진은 보내지 않습니다.
enum PersonLookupService {
    static func search(_ query: String) async throws -> [PersonLookup.Match] {
        async let direct = get("www.wikidata.org", ["action": "wbsearchentities", "language": "ko", "uselang": "ko", "type": "item", "limit": "20", "search": query])
        async let wiki = try? get("ko.wikipedia.org", ["action": "query", "generator": "search", "gsrlimit": "10", "prop": "pageprops", "ppprop": "wikibase_item", "gsrsearch": query])
        let ids = Array(try PersonLookup.searchIDs(wikidata: await direct, wikipedia: await wiki).prefix(30))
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

    /// 프로그램의 위키백과 문서입니다. 제목이 그 이름이고 방송이나 웹 예능을 다룬 문서만 씁니다.
    static func program(_ name: String) async -> (title: String, url: String, text: String)? {
        struct Response: Decodable {
            struct Query: Decodable { struct Page: Decodable { let title: String, extract: String?, index: Int? }; let pages: [Page]? }
            let query: Query?
        }
        guard let data = try? await get("ko.wikipedia.org", ["action": "query", "generator": "search", "gsrlimit": "3", "gsrsearch": name, "prop": "extracts", "explaintext": "1", "exlimit": "1"]),
              let found = try? JSONDecoder().decode(Response.self, from: data).query?.pages else { return nil }
        func key(_ text: String) -> String { text.replacing(/\s*\([^)]*\)/, with: "").lowercased().filter { $0.isLetter || $0.isNumber } }
        guard let page = found.sorted(by: { ($0.index ?? 9) < ($1.index ?? 9) }).first(where: { key($0.title) == key(name) }) else { return nil }
        var text = page.extract ?? ""
        if text.isEmpty, let data = try? await get("ko.wikipedia.org", ["action": "query", "titles": page.title, "prop": "extracts", "explaintext": "1"]) {
            text = (try? JSONDecoder().decode(Response.self, from: data).query?.pages?.first?.extract) ?? ""
        }
        guard text.prefix(600).contains(/프로그램|예능|방송|웹\s?예능|유튜브|토크쇼|라디오/) else { return nil }
        let path = page.title.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? page.title
        return (page.title, "https://ko.wikipedia.org/wiki/\(path)", text)
    }

    static func imageURL(_ file: String?) -> URL? {
        guard let file, !file.isEmpty else { return nil }
        return URL(string: "https://commons.wikimedia.org/wiki/Special:FilePath")?.appending(path: file).appending(queryItems: [.init(name: "width", value: "120")])
    }

    static func additionalPortraits(_ match: PersonLookup.Match) async throws -> [String] {
        struct Response: Decodable {
            struct Query: Decodable {
                struct Page: Decodable { let title: String }
                let pages: [String: Page]?
            }
            let query: Query?
        }
        var params = ["action": "query", "generator": "search", "gsrsearch": "haswbstatement:P180=" + match.id,
                      "gsrnamespace": "6", "gsrlimit": "12"]
        if let category = match.commonsCategory, !category.isEmpty {
            params = ["action": "query", "generator": "categorymembers", "gcmtitle": "Category:" + category,
                      "gcmtype": "file", "gcmlimit": "16"]
        }
        let data = try await get("commons.wikimedia.org", params)
        let pages = try JSONDecoder().decode(Response.self, from: data).query?.pages ?? [:]
        return pages.values.map { String($0.title.dropFirst(5)) }.filter {
            ["jpg", "jpeg", "png", "webp"].contains(($0 as NSString).pathExtension.lowercased())
        }.sorted()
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

    /// 그 사람이 나오는 화면의 자막·이름표를 기기 안에서 읽어 이름 후보를 만듭니다. `people`은 견줘 볼 다른 화면을 고르는 데 씁니다.
    static func hints(for person: RecognizedPerson, among people: [RecognizedPerson]) async -> [PersonLookup.NameHint] {
        let own = PersonLookup.readingTimes(for: person)
        guard let first = own.first else { return [] }
        let paths = Set(own.map(\.path))
        // 다른 사람들이 나오는 화면. 누구에게나 뜨는 이름과 로고를 가려내며, 인물마다 같은 화면을 써서 한 번만 읽습니다.
        let pool = people.flatMap { PersonLookup.readingTimes(for: $0, limit: 6) }.filter { paths.contains($0.path) }.sorted { ($0.path, $0.time) < ($1.path, $1.time) }
        let others = PersonStoryEngine.stratifiedSample(pool, limit: 48).filter { o in !own.contains { $0.path == o.path && abs($0.time - o.time) < 1 } }
        let read = await ScreenTextReader.shared.lines(own + others)
        guard !Task.isCancelled else { return [] }
        return PersonLookup.nameHints(own: Array(read.prefix(own.count)), others: Array(read.dropFirst(own.count)),
                                      title: URL(filePath: first.path).deletingPathExtension().lastPathComponent)
    }
}

/// 화면 글자 읽기. 같은 화면은 다시 읽지 않습니다.
actor ScreenTextReader {
    static let shared = ScreenTextReader()
    private var cache: [String: [PersonLookup.ScreenLine]] = [:]

    func lines(_ times: [(path: String, time: TimeInterval)]) async -> [[PersonLookup.ScreenLine]] {
        func key(_ t: (path: String, time: TimeInterval)) -> String { "\(t.path)#\(Int((t.time * 10).rounded()))" }
        var waiting = times.filter { cache[key($0)] == nil }[...]
        if cache.count > 4000 { cache.removeAll(); waiting = times[...] }
        await withTaskGroup(of: (String, [PersonLookup.ScreenLine]?).self) { group in
            func next() {
                guard !Task.isCancelled, let t = waiting.popFirst() else { return }
                let k = key(t)
                group.addTask(priority: .utility) { (k, await Self.read(t.path, at: t.time)) }
            }
            for _ in 0..<4 { next() }
            while let (k, lines) = await group.next() {
                if let lines { cache[k] = lines }
                next()
            }
        }
        return times.map { cache[key($0)] ?? [] }
    }

    private var isWarm = false

    /// 앱을 켜고 처음 글자를 읽을 때는 준비에 30초쯤 걸립니다. 색인이 끝나면 미리 해 둡니다.
    func warmUp() {
        guard !isWarm else { return }
        isWarm = true
        Task.detached(priority: .background) {
            guard let context = CGContext(data: nil, width: 320, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "이름 Name", attributes: [.init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, 40, nil) as Any]))
            context.textPosition = CGPoint(x: 20, y: 45)
            CTLineDraw(line, context)
            guard let image = context.makeImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["ko-KR", "en-US"]
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
        }
    }

    private static func read(_ path: String, at seconds: TimeInterval) async -> [PersonLookup.ScreenLine]? {
        guard !Task.isCancelled, let image = await PersonRecognitionService.frame(url: URL(filePath: path), at: seconds) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        return (request.results ?? []).compactMap { box in
            guard let best = box.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
            return .init(best.string, x: box.boundingBox.minX, y: box.boundingBox.midY)
        }
    }
}


/// Only the video index thumbnail is eligible for reverse search. Chat attachments are never used.
enum PersonWebSearch {
    static let keyAccount = "person-google-cloud-vision"
    static let preference = "person.allowGoogleWebDetection"

    struct Result: Sendable {
        var names: [String] = []
        var note = ""
    }

    static func parse(_ data: Data, candidates: [String]) throws -> [String] {
        struct Response: Decodable {
            struct Item: Decodable {
                struct Detection: Decodable {
                    struct Entity: Decodable { let description: String? }
                    struct Page: Decodable { let pageTitle: String? }
                    let webEntities: [Entity]?
                    let pagesWithMatchingImages: [Page]?
                }
                struct Failure: Decodable { let code: Int? }
                let error: Failure?
                let webDetection: Detection?
            }
            let responses: [Item]
        }
        guard let item = try JSONDecoder().decode(Response.self, from: data).responses.first,
              item.error == nil else { throw URLError(.badServerResponse) }
        let labels = item.webDetection?.webEntities?.compactMap(\.description) ?? []
        let titles = item.webDetection?.pagesWithMatchingImages?.compactMap(\.pageTitle) ?? []
        return PersonLookup.webNameHits(candidates, descriptions: labels + titles)
    }

    static func check(_ person: RecognizedPerson, candidates: [String]) async -> Result {
        guard UserDefaults.standard.bool(forKey: preference), person.recognitionKind != .voice,
              !Task.isCancelled, let jpeg = person.thumbnailJPEGData, !jpeg.isEmpty else { return Result() }
        let key = APIKeyStore.read(rawAccount: keyAccount)
        guard !key.isEmpty else { return Result(note: "웹 이미지 검색 키를 설정해 주세요.") }
        do {
            var request = URLRequest(url: URL(string: "https://vision.googleapis.com/v1/images:annotate")!, timeoutInterval: 16)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            let one: [String: Any] = ["image": ["content": jpeg.base64EncodedString()],
                                      "features": [["type": "WEB_DETECTION", "maxResults": 20]]]
            request.httpBody = try JSONSerialization.data(withJSONObject: ["requests": [one]])
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let hits = try parse(data, candidates: candidates)
            return Result(names: hits, note: hits.isEmpty ? "웹 이미지 검색에서 후보 이름을 찾지 못했습니다." :
                "웹 이미지 검색에 나온 이름 · " + hits.joined(separator: ", "))
        } catch {
            return Result(note: "웹 이미지 검색 실패 · API 키와 연결을 확인하세요.")
        }
    }

    /// Compare public portraits locally. A photo with multiple faces is ambiguous.
    static func portrait(_ file: String) async -> PersonRecognitionService.Reference? {
        guard !Task.isCancelled, !file.isEmpty,
              let url = URL(string: "https://commons.wikimedia.org/wiki/Special:FilePath")?.appending(path: file)
                .appending(queryItems: [.init(name: "width", value: "500")]) else { return nil }
        do {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("VideoEditorPersonLookup/1.0", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType?.hasPrefix("image/") == true,
                  response.expectedContentLength < 4_000_000 else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4_000_000 else { return nil }
                data.append(byte)
            }
            let faces = try await PersonRecognitionService.shared.references(.clipboard(data))
            return faces.count == 1 ? faces.first : nil
        } catch { return nil }
    }
}
