import Foundation

/// 분산 워커에 설치하는, 그림을 읽는 모델입니다. 얼굴이 같은 사람인지 견줄 때 씁니다. 이름은 tools/RemoteWorker/vision.sh와 같습니다.
public enum VisionModel: String, Codable, Sendable, CaseIterable, Identifiable {
    case gemma = "gemma3-4b"
    case qwen = "qwen3-vl-4b"
    public var id: String { rawValue }
    public var title: String { self == .gemma ? "Gemma 3 4B" : "Qwen3-VL 4B" }
    /// 물어볼 모델을 고르는 차례입니다. Gemma 3 4B는 실제 토론 영상에서 다른 사람 10쌍을 모두 같은 사람이라고 답해, 사용자가 직접 고를 때만 씁니다.
    public static func order(preferring model: Self?) -> [Self] { model == .gemma ? [.gemma, .qwen] : [.qwen] }
    public var downloadGB: Double { self == .gemma ? 3.3 : 3.0 }
}
