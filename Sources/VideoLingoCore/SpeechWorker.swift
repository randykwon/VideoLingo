import Foundation

/// 더빙 목소리입니다. 실제 사람이 아닌 만들어 낸 목소리입니다.
/// 분산 워커는 `base` 두 가지만 읽고(tools/RemoteWorker/tts_server.py의 VOICES), 나머지는 받은 음성의 높이와 음색을 바꿔 만듭니다.
public enum SpeechVoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case woman, man, womanBright, manBright, womanLow, manLow
    public var id: String { rawValue }

    public var base: SpeechVoice { [.woman, .womanBright, .womanLow].contains(self) ? .woman : .man }
    /// 앱에 든 견본(voice_woman.wav, voice_man.wav)에서 잰 높이(Hz)입니다.
    var pitch: Double { (base == .woman ? 238 : 93) * pow(2, cents / 1200) }
    /// 반음의 1/100 단위입니다.
    public var cents: Double {
        switch self {
        case .woman, .man: 0
        case .womanBright: 220
        case .womanLow: -240
        case .manBright: 260
        case .manLow: -200
        }
    }
}

/// 번역 음성을 만들 수 있는 분산 워커입니다.
public struct SpeechWorker: Codable, Sendable, Equatable {
    public static let modelID = "qwen3-tts-1.7b"
    /// 서버가 한 번에 받는 글자 수입니다(tts_server.py의 MAX_TEXT).
    public static let maximumText = 500

    public let name: String
    public let baseURL: URL
    public let token: String

    public init(name: String, baseURL: URL, token: String) {
        self.name = name
        self.baseURL = baseURL
        self.token = token
    }

    public func request(text: String, language: String, voice: SpeechVoice) throws -> URLRequest {
        struct Body: Encodable { let text, language, voice: String }
        // 처음에는 서버가 모델을 올리느라 오래 걸립니다. 서버가 스스로 포기하는 시간(300초)보다 길게 기다립니다.
        var request = URLRequest(url: baseURL.appending(path: "v1/audio/speech"), timeoutInterval: 330)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(Body(text: String(text.prefix(Self.maximumText)), language: language, voice: voice.base.rawValue))
        return request
    }
}
