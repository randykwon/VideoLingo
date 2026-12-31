import Foundation

/// 분산 워커에 설치하는, 그림을 읽는 모델입니다. 얼굴이 같은 사람인지 견줄 때 씁니다. 이름은 tools/RemoteWorker/vision.sh와 같습니다.
public enum VisionModel: String, Codable, Sendable, CaseIterable, Identifiable {
    case gemma = "gemma3-4b"
    case qwen = "qwen3-vl-4b"
    public var id: String { rawValue }
    public var title: String { self == .gemma ? "Gemma 3 4B" : "Qwen3-VL 4B" }
    public var downloadGB: Double { self == .gemma ? 3.3 : 3.0 }
}
