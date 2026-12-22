import Foundation
import VideoLingoCore

/// 워커가 돌려보내는 분석 결과입니다. 원본 경로는 담지 않습니다.
struct AnalysisWorkerResult: Codable, Sendable {
    struct Shot: Codable, Sendable {
        var start: Double
        var end: Double
        var record: FootageIndexService.VisualRecord
    }

    var cuts: [String] = []
    var quality: [SceneEvidence]?
    var sounds: [SceneEvidence]?
    var shots: [Shot] = []
    var faces: [FaceSample] = []
    /// 화면을 한 장도 읽지 못했습니다.
    var unreadable = false
}

/// 페어링한 Mac에서 창 없이 분석만 하고 끝나는 실행 방식입니다. `watchdog.py`가 작업마다 한 번 실행합니다.
///
///     VAutoLang --analysis-worker probe
///     VAutoLang --analysis-worker run <영상> <job.json> <result.json>
///
/// `@@`로 시작하는 줄에 JSON으로 상태를 알립니다.
enum AnalysisWorkerCommand {
    static let argument = "--analysis-worker"
    static var isRequested: Bool { CommandLine.arguments.contains(argument) }

    private struct Line: Encodable {
        var progress: Double?
        var message: String?
        var error: String?
        var ffmpeg: Bool?
        var faceBackend: String?
    }

    static func main() -> Never {
        Task.detached(priority: .userInitiated) {
            do {
                try await run(Array(CommandLine.arguments.drop { $0 != argument }.dropFirst()))
                exit(0)
            } catch {
                report(Line(error: error.localizedDescription))
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func report(_ line: Line) {
        guard let data = try? JSONEncoder().encode(line) else { return }
        FileHandle.standardOutput.write(Data("@@".utf8) + data + Data("\n".utf8))
    }

    private static func run(_ arguments: [String]) async throws {
        if arguments.first == "probe" {
            report(Line(ffmpeg: FFmpegToolLocator.executable(named: "ffmpeg") != nil,
                        faceBackend: await PersonRecognitionService.shared.activeBackendName()))
            return
        }
        guard arguments.first == "run", arguments.count == 4 else { throw VideoLingoError.invalidPayload }
        let job = try JSONDecoder().decode(WorkerAnalysisJob.self, from: Data(contentsOf: URL(filePath: arguments[2])))
        let result = try await perform(job, url: URL(filePath: arguments[1])) { report(Line(progress: $0, message: $1)) }
        try JSONEncoder().encode(result).write(to: URL(filePath: arguments[3]), options: .atomic)
    }

    static func perform(_ job: WorkerAnalysisJob, url: URL,
                        progress: @escaping @Sendable (Double, String) -> Void) async throws -> AnalysisWorkerResult {
        var result = AnalysisWorkerResult()
        let scenes = SceneCutDetectionService.shared
        switch job.kind {
        case .cuts:
            for (offset, range) in job.cuts.enumerated() {
                progress(Double(offset) / Double(job.cuts.count), String(localized: "화면 전환 분석"))
                result.cuts.append(try await scenes.rawCuts(url: url, range: range))
            }
        case .scenes:
            progress(0.02, String(localized: "화면 전환 분석"))
            for range in job.cuts { result.cuts.append(try await scenes.rawCuts(url: url, range: range)) }
            progress(0.2, String(localized: "화질·무음 확인"))
            result.quality = try? await scenes.quality(url: url, duration: job.duration)
            if job.sounds {
                progress(0.35, String(localized: "소리 분류"))
                result.sounds = try? await SoundEvents.analyze(url)
            }
            guard job.frames else { break }
            let cards = try await FootageIndexService.shots(url: url, duration: job.duration)
            for (offset, card) in cards.enumerated() {
                progress(0.4 + 0.6 * Double(offset) / Double(cards.count), String(localized: "화면 글자·장면 분석"))
                if let record = try await FootageIndexService.visualRecord(for: card, url: url) {
                    result.shots.append(.init(start: card.start, end: card.end, record: record))
                }
            }
        case .faces:
            let faces = PersonRecognitionService.shared
            if let backend = job.faceBackend {
                guard await faces.activeBackendName() == backend else {
                    throw VideoLingoError.modelUnavailable(String(localized: "얼굴 모델이 마스터와 다릅니다."))
                }
            }
            let ranges = job.ranges?.filter { $0.start <= $0.end }.map { $0.start...$0.end }
            result.faces = try await faces.scanFaces(
                sources: [.init(path: url.path, duration: job.duration, ranges: ranges)], rangeStep: job.step,
                onProgress: { value, _ in progress(value, String(localized: "얼굴 분석")) })
            result.unreadable = await !faces.unreadableSources.isEmpty
        }
        return result
    }
}
