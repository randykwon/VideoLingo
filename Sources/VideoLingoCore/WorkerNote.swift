import Foundation

/// 분산 워커가 한 구간에 남기는 "누가 어떤 모델로 했는지" 표시입니다.
/// 작업의 모델 이름은 이어 하기와 결과 찾기에 쓰는 열쇠라 바꾸지 않고, 실제로 일한 모델은 여기에 따로 적습니다.
public enum WorkerNote {
    private static let prefix = "분산 워커 · ", separator = " · "

    public static func text(name: String, model: String) -> String {
        prefix + name + (model.isEmpty ? "" : separator + model)
    }

    /// "이름 · 모델"입니다. 이 Mac에서 한 구간이면 nil입니다.
    public static func worker(in notes: [String]?) -> String? {
        notes?.last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    static func model(in notes: [String]?) -> String? {
        guard let worker = worker(in: notes), let cut = worker.range(of: separator, options: .backwards) else { return nil }
        return String(worker[cut.upperBound...])
    }

    /// 품질을 견줄 때 세는 메모 수입니다. 어디서 했는지는 품질과 상관없습니다.
    public static func qualityCount(_ notes: [String]?) -> Int { notes?.count { !$0.hasPrefix(prefix) } ?? 0 }
}
