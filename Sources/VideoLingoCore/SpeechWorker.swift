import Foundation

/// 더빙 목소리입니다. 실제 사람이 아닌 만들어 낸 목소리입니다.
/// 분산 워커는 `base`만 읽습니다(tools/RemoteWorker/tts_server.py의 VOICES와 MADE). 밝은·낮은 목소리는 받은 음성의 높이와 음색을 바꿔 만듭니다.
public enum SpeechVoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case woman, man, womanBright, manBright, womanLow, manLow
    // 워커가 만들어 둔 목소리입니다. 앱에는 견본이 없어 워커에서 받은 뒤에 고를 수 있습니다.
    case womanYoung, womanClear, womanHusky, womanMature, womanElder
    case manYoung, manSoft, manClear, manDeep, manElder
    public var id: String { rawValue }

    /// 어느 워커에나 있는 목소리입니다.
    public static let standard: [SpeechVoice] = [.woman, .man, .womanBright, .manBright, .womanLow, .manLow]
    /// 워커가 따로 만들어야 하는 목소리입니다.
    public static let made = allCases.filter { !standard.contains($0) }
    public var isMade: Bool { !Self.standard.contains(self) }
    public var isWoman: Bool { rawValue.hasPrefix("woman") }

    public var base: SpeechVoice { isMade ? self : isWoman ? .woman : .man }
    /// 앱에 든 견본(voice_woman.wav, voice_man.wav)에서 잰 높이(Hz)입니다. 워커가 만드는 목소리는 tts_server.py의 MADE와 같은 값입니다.
    var pitch: Double {
        let basis: Double = switch base {
        case .womanYoung: 255
        case .womanClear: 215
        case .womanHusky: 190
        case .womanMature: 200
        case .womanElder: 180
        case .manYoung: 140
        case .manSoft: 120
        case .manClear: 110
        case .manDeep: 85
        case .manElder: 125
        default: isWoman ? 238 : 93
        }
        return basis * pow(2, cents / 1200)
    }
    /// 반음의 1/100 단위입니다.
    public var cents: Double {
        switch self {
        case .womanBright: 220
        case .womanLow: -240
        case .manBright: 260
        case .manLow: -200
        default: 0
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
    /// 이 워커에 있는 `made` 목소리입니다.
    public let madeVoices: Set<SpeechVoice>?

    public init(name: String, baseURL: URL, token: String, engine: SpeechEngine = .qwen, madeVoices: Set<SpeechVoice> = []) {
        self.name = name
        self.baseURL = baseURL
        self.token = token
        self.engine = engine
        self.madeVoices = madeVoices.isEmpty ? nil : madeVoices
    }

    public func speaks(_ voice: SpeechVoice) -> Bool { !voice.isMade || madeVoices?.contains(voice) == true }

    /// 목소리의 견본을 받습니다.
    public func sampleRequest(_ voice: SpeechVoice) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: "v1/audio/voices/\(voice.rawValue)"), timeoutInterval: 30)
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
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
