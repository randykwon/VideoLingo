// Copyright (c) 2025 Prince Canuma, 2026 Neywa Labs Inc. MIT License.
// mlx-audio-swift v0.2.2의 Cohere Transcribe 2를 이 앱의 MLX 버전에 맞춰 옮긴 것입니다.
// https://github.com/Neywa-Labs/mlx-audio-swift (라이선스 전문: CohereTranscribe2-LICENSE)

import Foundation

enum STTError: LocalizedError {
    case modelNotInitialized(String), invalidInput(String)
    var errorDescription: String? {
        switch self { case .modelNotInitialized(let text), .invalidInput(let text): text }
    }
}

struct STTGenerateParameters: Sendable {
    var maxTokens = 1024
    var language: String? = "auto"
}

struct STTOutput {
    var text: String
    var segments: [[String: Any]]
    var language: String?
}

func transcriptDelta(from previous: String, to current: String, complete: Bool = false) -> String? {
    let sent = previous.unicodeScalars, text = current.unicodeScalars
    guard !text.elementsEqual(sent) else { return nil }
    guard complete || (text.last != "\u{FFFD}" && !sent.starts(with: text)) else { return nil }
    guard text.starts(with: sent) else { return current }
    return String(String.UnicodeScalarView(text.dropFirst(sent.count)))
}
