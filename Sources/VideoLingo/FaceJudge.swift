import AppKit
import VideoLingoCore

/// 두 얼굴이 같은 사람인지 분산 워커의 그림 읽는 모델에 묻습니다. 얼굴 사진은 사용자가 등록한 워커에만 보냅니다.
struct FaceJudge: Sendable {
    let title: String
    /// 앞 사진과 뒤 사진이 같은 사람인지입니다. 답을 알아볼 수 없으면 nil입니다.
    let ask: @Sendable (_ first: Data, _ second: Data) async throws -> Bool?

    /// 작은 모델은 사진 순서에 따라 답이 바뀔 때가 있어, 같다는 답은 순서를 바꿔 한 번 더 확인합니다.
    func isSame(_ first: Data, _ second: Data) async throws -> Bool? {
        guard let answer = try await ask(first, second) else { return nil }
        guard answer else { return false }
        return try await ask(second, first)
    }

    /// 고른 모델이 켜진 워커가 없으면 다른 모델을 씁니다.
    @MainActor static func ready(preferring model: VisionModel?) -> FaceJudge? {
        let order = (model.map { [$0] } ?? []) + [.qwen, .gemma]
        return order.lazy.compactMap { on($0) }.first
    }

    @MainActor static func on(_ model: VisionModel, server name: String? = nil) -> FaceJudge? {
        let servers = RemoteWorkerPool.shared.visionServers(model)
        guard let server = servers.first(where: { $0.name == name }) ?? servers.first else { return nil }
        // 처음에는 모델을 메모리에 올리느라 오래 걸립니다.
        let client = ExternalLLMClient(configuration: server.configuration, timeout: 150, maxAttempts: 1)
        return FaceJudge(title: model.title) { first, second in
            FaceMerge.answer(try await client.completeWithImages(instructions: FaceMerge.instructions, prompt: FaceMerge.prompt, jpegImages: [first, second],
                                                                 maximumTokens: 60, schema: FaceMerge.schema))
        }
    }

    /// 견줄 모델들입니다. 빠르기를 공평하게 재도록 둘 다 설치한 워커가 있으면 그 워커에서 합니다.
    @MainActor static func all() -> [FaceJudge] {
        let names = VisionModel.allCases.map { Set(RemoteWorkerPool.shared.visionServers($0).map(\.name)) }
        let shared = names.dropFirst().reduce(names.first ?? []) { $0.intersection($1) }.sorted().first
        return VisionModel.allCases.compactMap { on($0, server: shared) }
    }

    /// 한 사람의 얼굴 몇 장을 옆으로 이어 붙입니다.
    static func strip(_ faces: [Data], side: Int = 256) -> Data? {
        let images = faces.prefix(3).compactMap { NSBitmapImageRep(data: $0)?.cgImage }
        guard !images.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side * images.count, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        for (index, image) in images.enumerated() {
            let scale = CGFloat(side) / CGFloat(max(image.width, image.height)), width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
            context.draw(image, in: CGRect(x: CGFloat(index * side) + (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2, width: width, height: height))
        }
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) }
    }
}

/// 답을 아는 얼굴로 견준 결과입니다.
struct FaceJudgeScore: Identifiable, Sendable {
    let title: String
    /// 같은 사람인 문제와 다른 사람인 문제를 따로 셉니다. 다른 사람을 합치는 실수가 더 나쁩니다.
    var same = (right: 0, total: 0)
    var different = (right: 0, total: 0)
    var seconds: [Double] = []
    var problem: String?
    var id: String { title }
    /// 처음 한 번은 모델을 올리는 시간이 들어가 뺍니다.
    var pace: Double? { seconds.count > 1 ? seconds.dropFirst().reduce(0, +) / Double(seconds.count - 1) : nil }
}
