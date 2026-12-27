import Foundation

/// 이 Mac에서 돌리는 Cohere Transcribe 2 음성 인식 모델(Apache 2.0). 다른 큰 모델과 같은 모델 폴더에 둡니다.
public enum CohereSTTModel {
    public static let id = "cohere-transcribe-2.0-8bit"
    public static let displayName = "Cohere Transcribe 2 · 8비트"
    public static let repository = "nativ-community/cohere-transcribe-2.0-8bit"
    public static let weightsBytes: Int64 = 2_567_665_097
    public static let languages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
    /// 가중치는 마지막에 받습니다. 가중치가 제 크기로 있으면 나머지도 있습니다.
    public static let files = ["LICENSE", "config.json", "processor_config.json", "tokenizer.json", "tokenizer_config.json", weightsFile]
    public static let weightsFile = "model.safetensors"

    /// `models`는 앱의 Models 폴더입니다. 큰 모델은 그 옆 ManagedModels에 있고, 외장 드라이브로 옮겼으면 그리로 이어집니다.
    public static func folder(models: URL) -> URL {
        models.deletingLastPathComponent().appending(path: "ManagedModels/\(id)", directoryHint: .isDirectory)
    }

    public static func isInstalled(at folder: URL) -> Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) } && weightsAreComplete(at: folder)
    }

    public static func weightsAreComplete(at folder: URL) -> Bool {
        let file = folder.appending(path: weightsFile).resolvingSymlinksInPath()
        return (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) == weightsBytes
    }

    /// 고른 언어를 모델이 아는 말로 바꿉니다. 고르지 않았으면 스스로 찾고, 지원하지 않으면 nil입니다.
    public static func language(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code != "auto" else { return "auto" }
        let base = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return languages.contains(base) ? base : nil
    }

    /// 낱말을 자막 문장으로 묶습니다: 문장이 끝나거나, 길게 쉬거나, 너무 길어지면 나눕니다.
    public static func sentences(_ words: [SpokenWord], maxDuration: Double = 12) -> [[SpokenWord]] {
        var out: [[SpokenWord]] = []
        for word in words {
            if let last = out.last?.last, let first = out.last?.first,
               last.text.range(of: #"[.!?。！？…][\p{Pe}\p{Pf}"']*$"#, options: .regularExpression) == nil || last.text.range(of: #"^\p{L}\.$"#, options: .regularExpression) != nil,
               word.start - last.end < 0.8, word.end - first.start <= maxDuration {
                out[out.count - 1].append(word)
            } else {
                out.append([word])
            }
        }
        return out
    }
}
