import Foundation
import Synchronization

/// LLM 응답 형식을 JSON 스키마로 강제합니다(OpenAI `response_format: json_schema`).
/// llama.cpp server·Ollama·LM Studio·vLLM·OpenAI가 이 형식을 문법(grammar)으로 바꿔 지키게 합니다.
/// 지원하지 않는 서버면 스키마 없이 한 번 더 보내고, 그 서버에는 다시 보내지 않습니다.
public struct LLMResponseSchema: Sendable, Equatable {
    public var name: String
    /// JSON Schema 본문(JSON 문자열).
    public var schemaJSON: String

    /// 적은 순서 그대로 보낼지. 서버는 받은 순서대로 답을 쓰게 하므로, 도구를 고르기 전에 인자부터 쓰면 엉뚱한 도구를 고릅니다.
    public var ordered: Bool

    public init(name: String, schemaJSON: String, ordered: Bool = false) {
        self.name = name
        self.schemaJSON = schemaJSON
        self.ordered = ordered
    }

    var schemaObject: Any? {
        schemaJSON.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
}

/// OpenAI 호환 채팅 API를 쓰는 외부 LLM 서버 클라이언트입니다.
/// Ollama·LM Studio·llama.cpp server·vLLM·LocalAI처럼 API 키 없이 도는 로컬/사내 서버를 상정하며,
/// 키가 필요한 서버를 위해 인증 헤더는 값이 있을 때만 붙입니다.
public struct ExternalLLMClient: Sendable {
    public struct Configuration: Sendable, Equatable {
        public let endpoint: URL
        public let model: String
        public let apiKey: String?
        /// Qwen3가 사고 과정을 쓰지 않고 바로 답하게 합니다.
        public var skipsThinking = false
        /// `response_format`을 받고도 조용히 무시하는 서버입니다. 형식을 지시문에 적어 보내고, 답은 부른 쪽이 확인합니다.
        public var writesSchemaInPrompt = false
        /// 번역과 모델을 함께 쓰는 서버처럼 답이 늦을 수 있는 곳은 부른 쪽이 정한 것보다 오래 기다립니다.
        public var minimumTimeout: TimeInterval = 0

        /// 사용자가 넣은 주소를 관대하게 받아들입니다.
        /// `http://localhost:11434`, `.../v1`, `.../v1/chat/completions` 모두 같은 곳을 가리키게 만듭니다.
        public init?(endpoint: String, model: String, apiKey: String?) {
            let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !modelName.isEmpty else { return nil }
            let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
            var normalized = withScheme
            while normalized.hasSuffix("/") { normalized.removeLast() }
            if let host = URL(string: normalized)?.host?.lowercased(), host == "api.anthropic.com" {
                normalized = "https://api.anthropic.com/v1/messages"
            } else if URL(string: normalized)?.host?.lowercased() == "generativelanguage.googleapis.com" {
                normalized = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
            } else if !normalized.hasSuffix("/chat/completions") {
                if !normalized.hasSuffix("/v1") { normalized += "/v1" }
                normalized += "/chat/completions"
            }
            guard let url = URL(string: normalized) else { return nil }
            self.endpoint = url
            self.model = modelName
            let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.apiKey = (key?.isEmpty ?? true) ? nil : key
        }
    }

    public let configuration: Configuration
    public var timeout: TimeInterval
    public var maxAttempts: Int
    private let session: URLSession

    public init(
        configuration: Configuration,
        timeout: TimeInterval = 180,
        maxAttempts: Int = 3,
        session: URLSession = .shared
    ) {
        self.configuration = configuration
        self.timeout = max(timeout, configuration.minimumTimeout)
        self.maxAttempts = max(1, maxAttempts)
        self.session = session
    }

    /// 시스템 지시와 사용자 프롬프트를 보내고 응답 본문만 돌려줍니다.
    /// 일시적 네트워크 오류나 429/5xx 응답은 지수 백오프로 재시도하며, 작업 취소는 즉시 전파합니다.
    public func complete(instructions: String, prompt: String, maximumTokens: Int, schema: LLMResponseSchema? = nil) async throws -> String {
        var instructions = instructions, schema = schema
        if configuration.writesSchemaInPrompt {
            if let format = schema { instructions += "\nReturn only JSON conforming to this schema.\n" + format.schemaJSON }
            // Qwen3는 이 표시가 없으면 사고 과정에 토큰을 다 씁니다.
            if configuration.model.lowercased().contains("qwen3") { instructions += "\n/no_think" }
            schema = nil
        } else if configuration.skipsThinking, configuration.model.lowercased().contains("qwen3") {
            instructions += "\n/no_think"
        }
        let messages: [[String: Any]] = [
            ["role": "system", "content": instructions],
            ["role": "user", "content": prompt]
        ]
        return try await sendChatRequest(messages: messages, maximumTokens: maximumTokens, schema: schema)
    }

    /// 오픈웨이트 VLM(Qwen3-VL · Qwen2.5-VL · InternVL · Gemma3 등 OpenAI 호환 멀티모달 서버)에
    /// 텍스트 프롬프트와 JPEG 이미지 목록을 함께 전송해 응답 본문을 반환합니다.
    public func completeWithImages(
        instructions: String,
        prompt: String,
        jpegImages: [Data],
        maximumTokens: Int = 1200,
        schema: LLMResponseSchema? = nil
    ) async throws -> String {
        var userContent: [[String: Any]] = [
            ["type": "text", "text": prompt]
        ]
        for jpeg in jpegImages where !jpeg.isEmpty {
            let b64 = jpeg.base64EncodedString()
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(b64)"]
            ])
        }
        let messages: [[String: Any]] = [
            ["role": "system", "content": instructions],
            ["role": "user", "content": userContent]
        ]
        return try await sendChatRequest(messages: messages, maximumTokens: maximumTokens, schema: schema)
    }

    /// 스키마 강제를 거부한 서버(주소|모델) 목록입니다.
    private static let schemaUnsupported = Mutex<Set<String>>([])

    /// 이 서버·모델에 JSON 스키마 강제를 쓸 수 있는지(아직 거부당하지 않았는지) 알려 줍니다.
    public var acceptsResponseSchema: Bool {
        !Self.schemaUnsupported.withLock { $0.contains(schemaKey) }
    }

    #if DEBUG
    private static let sent = Mutex(0)
    /// 지금까지 서버에 보낸 요청 수. 채점할 때 요청 하나에 모델을 몇 번 부르는지 셉니다.
    public static var sentRequests: Int { sent.withLock { $0 } }
    #endif

    private var schemaKey: String { configuration.endpoint.absoluteString + "|" + configuration.model }

    private func sendChatRequest(messages: [[String: Any]], maximumTokens: Int, schema: LLMResponseSchema?) async throws -> String {
        guard let schema, let object = schema.schemaObject, acceptsResponseSchema else {
            return try await sendChatRequest(messages: messages, maximumTokens: maximumTokens, responseFormat: nil)
        }
        let format: [String: Any] = [
            "type": "json_schema",
            "json_schema": ["name": schema.name, "strict": false, "schema": object]
        ]
        do {
            return try await sendChatRequest(messages: messages, maximumTokens: maximumTokens, responseFormat: format, orderedSchema: schema.ordered ? schema.schemaJSON : nil)
        } catch let error as SchemaRejected {
            // 스키마를 모르는 서버: 기억해 두고 스키마 없이 다시 보냅니다(파서·복구 단계가 받아 줍니다).
            _ = error
            Self.schemaUnsupported.withLock { _ = $0.insert(schemaKey) }
            return try await sendChatRequest(messages: messages, maximumTokens: maximumTokens, responseFormat: nil)
        }
    }

    /// 딕셔너리는 순서를 잃으므로, 순서가 중요한 스키마는 원문을 그 자리에 끼웁니다.
    static func encoded(_ body: [String: Any], orderedSchema: String?) throws -> Data {
        guard let orderedSchema, var format = body["response_format"] as? [String: Any], var inner = format["json_schema"] as? [String: Any] else {
            return try JSONSerialization.data(withJSONObject: body)
        }
        var body = body
        let mark = "ordered-schema-" + UUID().uuidString
        inner["schema"] = mark
        format["json_schema"] = inner
        body["response_format"] = format
        let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        return Data(text.replacingOccurrences(of: "\"" + mark + "\"", with: orderedSchema).utf8)
    }

    private struct SchemaRejected: Error {}

    private func sendChatRequest(messages: [[String: Any]], maximumTokens: Int, responseFormat: [String: Any]?, orderedSchema: String? = nil) async throws -> String {
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try Self.authorize(&request, key: configuration.apiKey)
        let host = configuration.endpoint.host?.lowercased()
        // 추론(thinking) 모델은 사고 과정에 토큰을 먼저 씁니다. 여유가 부족하면 응답이 빈 채로 돌아오므로
        // 실측 기준으로 넉넉한 하한을 둡니다. (think:false·chat_template_kwargs는 Ollama에서 효과가 없었습니다.)
        let tokenBudget = max(1024, min(4096, maximumTokens))
        var body: [String: Any] = [
            "model": configuration.model,
            "temperature": 0,
            "stream": false,
            "max_tokens": tokenBudget,
            "messages": messages
        ]
        if let responseFormat { body["response_format"] = responseFormat }
        if host == "api.anthropic.com" {
            var system = messages.first?["content"] as? String ?? ""
            if let schema = responseFormat?["json_schema"] as? [String: Any], let object = schema["schema"] {
                let json = try JSONSerialization.data(withJSONObject: object)
                system += "\nReturn only JSON conforming to this schema.\n" + String(decoding: json, as: UTF8.self)
            }
            var user = messages.last ?? [:]
            if let blocks = user["content"] as? [[String: Any]] {
                user["content"] = blocks.map { block -> [String: Any] in
                    guard let image = block["image_url"] as? [String: String], let url = image["url"],
                          let base64 = url.split(separator: ",").last else { return block }
                    return ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": String(base64)]]
                }
            }
            body = ["model": configuration.model, "max_tokens": tokenBudget, "system": system, "messages": [user]]
        } else if host == "api.openai.com" {
            body.removeValue(forKey: "temperature")
            body.removeValue(forKey: "max_tokens")
            body["max_completion_tokens"] = tokenBudget
        }
        request.httpBody = try Self.encoded(body, orderedSchema: orderedSchema)
        #if DEBUG
        Self.sent.withLock { $0 += 1 }
        #endif

        var lastError: Error?
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: NoKeyRedirect.shared)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                let wrapped = VideoLingoError.modelUnavailable(
                    "외부 LLM 서버에 연결하지 못했습니다(\(configuration.endpoint.absoluteString)): \(error.localizedDescription)"
                )
                lastError = wrapped
                if attempt + 1 < maxAttempts && Self.isRetryableNetworkError(error) {
                    try await Task.sleep(for: .milliseconds(500 * (1 << attempt)))
                    continue
                }
                throw wrapped
            }

            guard let http = response as? HTTPURLResponse else {
                throw VideoLingoError.modelUnavailable("외부 LLM 서버 응답을 해석할 수 없습니다.")
            }
            guard (200..<300).contains(http.statusCode) else {
                if responseFormat != nil, [400, 404, 415, 422, 500, 501].contains(http.statusCode),
                   Self.looksLikeSchemaRejection(data) {
                    throw SchemaRejected()
                }
                let detail = configuration.apiKey == nil ? String((String(data: data, encoding: .utf8) ?? "").prefix(200)) : Self.statusHint(http.statusCode)
                let wrapped = VideoLingoError.modelUnavailable("외부 LLM 서버 오류 \(http.statusCode): \(detail)")
                lastError = wrapped
                if attempt + 1 < maxAttempts && Self.isRetryableStatusCode(http.statusCode) {
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    let delayMs = retryAfter.map { Int(min(15, max(0.5, $0)) * 1000) } ?? (600 * (1 << attempt))
                    try await Task.sleep(for: .milliseconds(delayMs))
                    continue
                }
                throw wrapped
            }

            if host == "api.anthropic.com" {
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let blocks = json?["content"] as? [[String: Any]] ?? []
                let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
                let cleaned = TranslationTextSanitizer.cleanLLMOutput(text)
                guard !cleaned.isEmpty else { throw VideoLingoError.modelUnavailable("Claude 응답에 텍스트가 없습니다. 모델과 출력 한도를 확인하세요.") }
                return cleaned
            }
            guard
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choices = object["choices"] as? [[String: Any]],
                let first = choices.first,
                let message = first["message"] as? [String: Any],
                let content = message["content"] as? String
            else {
                throw VideoLingoError.modelUnavailable("외부 LLM 서버가 예상과 다른 형식으로 응답했습니다.")
            }
            let cleaned = TranslationTextSanitizer.cleanLLMOutput(content)
            guard !cleaned.isEmpty else {
                // 추론 모델이 사고 과정만으로 토큰을 다 쓰면 실제로 이런 응답이 옵니다.
                if first["finish_reason"] as? String == "length" {
                    throw VideoLingoError.modelUnavailable(
                        "외부 LLM 서버가 길이 제한에 걸려 빈 응답을 반환했습니다(\(configuration.model)). 사고 과정이 없는 모델을 쓰거나 더 작은 청크 길이를 사용하세요."
                    )
                }
                let emptyError = VideoLingoError.modelUnavailable("외부 LLM 서버가 빈 응답을 반환했습니다(\(configuration.model)).")
                lastError = emptyError
                if attempt + 1 < maxAttempts {
                    try await Task.sleep(for: .milliseconds(400 * (1 << attempt)))
                    continue
                }
                throw emptyError
            }
            return cleaned
        }
        throw lastError ?? VideoLingoError.modelUnavailable("외부 LLM 서버 요청에 실패했습니다.")
    }

    /// 서버 오류 본문이 `response_format`/스키마/문법을 거부한 내용인지 봅니다.
    static func looksLikeSchemaRejection(_ data: Data) -> Bool {
        let text = (String(data: data, encoding: .utf8) ?? "").lowercased()
        return ["response_format", "json_schema", "schema", "grammar", "unsupported", "not supported", "unknown field", "extra inputs"]
            .contains { text.contains($0) }
    }

    private static func isRetryableStatusCode(_ code: Int) -> Bool {
        code == 408 || code == 429 || (500...504).contains(code)
    }

    private static func isRetryableNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    /// 설정 화면의 연결 테스트용입니다. 성공하면 모델이 돌려준 짧은 응답을 반환합니다.
    public func probe() async throws -> String {
        try await complete(
            instructions: "You are a connection test. Reply with the single word OK.",
            prompt: "Reply with OK.",
            maximumTokens: 16
        )
    }

    /// OpenAI 호환 서버의 `GET /v1/models`를 조회해 사용 가능한 모델 ID 목록을 가져옵니다.
    /// Ollama, LM Studio, vLLM, OpenAI, OpenRouter 등 모든 OpenAI 호환 서버에서 동작합니다.
    public static func fetchAvailableModels(
        endpoint: String,
        apiKey: String? = nil,
        timeout: TimeInterval = 15,
        session: URLSession = .shared
    ) async throws -> [String] {
        guard let modelsURL = modelsEndpointURL(from: endpoint) else {
            throw VideoLingoError.modelUnavailable("서버 주소를 올바르게 입력하세요 (예: http://localhost:11434/v1).")
        }
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try authorize(&request, key: trimmedKey)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request, delegate: NoKeyRedirect.shared)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw VideoLingoError.modelUnavailable("모델 목록 조회 실패(\(modelsURL.absoluteString)): \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw VideoLingoError.modelUnavailable("모델 목록 조회 오류 HTTP \(status) · \(statusHint(status))")
        }
        return try parseModelList(data)
    }

    public static func modelsEndpointURL(from endpoint: String) -> URL? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        var normalized = withScheme
        while normalized.hasSuffix("/") { normalized.removeLast() }
        switch URL(string: normalized)?.host?.lowercased() {
        case "api.anthropic.com": return URL(string: "https://api.anthropic.com/v1/models")
        case "generativelanguage.googleapis.com": return URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/models")
        default: break
        }
        if normalized.hasSuffix("/chat/completions") {
            normalized = String(normalized.dropLast("/chat/completions".count))
        }
        if !normalized.hasSuffix("/v1") && !normalized.hasSuffix("/models") {
            normalized += "/v1"
        }
        if !normalized.hasSuffix("/models") {
            normalized += "/models"
        }
        return URL(string: normalized)
    }

    public static func parseModelList(_ data: Data) throws -> [String] {
        struct ModelItem: Decodable {
            let id: String
            let created: Int?
            enum CodingKeys: CodingKey { case id, created }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                created = try? c.decode(Int.self, forKey: .created)
            }
        }
        struct OpenAIResponse: Decodable { let data: [ModelItem] }
        if let openAI = try? JSONDecoder().decode(OpenAIResponse.self, from: data) {
            var seen = Set<String>()
            return openAI.data.sorted {
                let lhs = $0.created ?? 0, rhs = $1.created ?? 0
                return lhs == rhs ? $0.id < $1.id : lhs > rhs
            }.compactMap { !$0.id.isEmpty && seen.insert($0.id).inserted ? $0.id : nil }
        }
        struct OllamaTag: Decodable { let name: String }
        struct OllamaResponse: Decodable { let models: [OllamaTag] }
        if let ollama = try? JSONDecoder().decode(OllamaResponse.self, from: data) {
            return Array(Set(ollama.models.map(\.name).filter { !$0.isEmpty })).sorted()
        }
        throw VideoLingoError.modelUnavailable("서버의 모델 목록 형식을 해석할 수 없습니다.")
    }
}

private final class NoKeyRedirect: NSObject, URLSessionTaskDelegate {
    static let shared = NoKeyRedirect()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let original = task.originalRequest
        let hasKey = original?.value(forHTTPHeaderField: "Authorization") != nil || original?.value(forHTTPHeaderField: "x-api-key") != nil
        completionHandler(hasKey ? nil : request)
    }
}

extension ExternalLLMClient {
    static func authorize(_ request: inout URLRequest, key: String?) throws {
        let host = request.url?.host?.lowercased() ?? ""
        if ["api.openai.com", "api.anthropic.com", "generativelanguage.googleapis.com", "openrouter.ai"].contains(host) {
            guard request.url?.scheme == "https", key?.isEmpty == false else {
                throw VideoLingoError.modelUnavailable("HTTPS 주소와 제공사 API 키를 확인하세요.")
            }
        }
        guard let key, !key.isEmpty else { return }
        if host == "api.anthropic.com" {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue(key, forHTTPHeaderField: "x-api-key")
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }
    static func statusHint(_ code: Int) -> String {
        switch code {
        case 401, 403: "API 키와 모델 사용 권한을 확인하세요."
        case 429: "요청 한도와 잔여 크레딧을 확인하세요."
        case 400, 404, 422: "모델 ID, 지원 기능과 입력 길이를 확인하세요."
        default: "서버 상태와 연결 주소를 확인하세요."
        }
    }
}
