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

/// 분산 워커가 번역 음성을 만드는 엔진입니다. 값은 서버가 알려 주는 이름(tools/RemoteWorker/tts_server.py의 ENGINES)과 같습니다.
public enum SpeechEngine: String, Codable, Sendable, CaseIterable, Identifiable {
    case qwen = "qwen3-tts-1.7b"
    case vox = "voxcpm2"
    public var id: String { rawValue }

    /// 서버가 알려 준 목록에서 아는 엔진만 고릅니다. 목록이 없으면 Qwen3-TTS만 있던 예전 서버입니다.
    public static func installed(_ models: [String]?) -> [SpeechEngine] {
        models.map { $0.compactMap(SpeechEngine.init) } ?? [.qwen]
    }

    public var title: String { self == .qwen ? "Qwen3-TTS" : "VoxCPM2" }
    /// 받는 양은 tools/RemoteWorker/tts.sh와 같습니다.
    public var downloadGB: Double { self == .qwen ? 3.1 : 3.2 }
    /// 만들어 둔 음성을 다시 쓸지 가르는 이름입니다. 소리를 만드는 방법이 바뀌면 숫자를 올려 새로 만들게 합니다(2: 줄마다 높이를 맞춤).
    public var cacheID: String { "\(rawValue)-2" }
}

/// 번역 음성을 만들 수 있는 분산 워커입니다.
public struct SpeechWorker: Codable, Sendable, Equatable {
    /// 서버가 한 번에 받는 글자 수입니다(tts_server.py의 MAX_TEXT).
    public static let maximumText = 500

    public let name: String
    public let baseURL: URL
    public let token: String
    /// 이 작업을 만들 엔진입니다.
    public let engine: SpeechEngine

    public init(name: String, baseURL: URL, token: String, engine: SpeechEngine = .qwen) {
        self.name = name
        self.baseURL = baseURL
        self.token = token
        self.engine = engine
    }

    /// `take`를 바꾸면 같은 글을 다르게 다시 말합니다. 예전 서버는 이 값을 몰라 늘 같은 음성을 줍니다.
    public func request(text: String, language: String, voice: SpeechVoice, take: Int = 0) throws -> URLRequest {
        struct Body: Encodable { let text, language, voice, model: String; let take: Int? }
        // 처음에는 서버가 모델을 올리느라 오래 걸립니다. 서버가 스스로 포기하는 시간(300초)보다 길게 기다립니다.
        var request = URLRequest(url: baseURL.appending(path: "v1/audio/speech"), timeoutInterval: 330)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(Body(text: String(text.prefix(Self.maximumText)), language: language, voice: voice.base.rawValue, model: engine.rawValue, take: take == 0 ? nil : take))
        return request
    }
}
