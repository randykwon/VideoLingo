import Foundation
import Synchronization
import VideoLingoCore

/// 받아쓰기를 원격으로 고른 작업이 구간을 분산 워커들에 나눠 맡깁니다.
final class RemoteTranscriber: Sendable {
    private let rota: WorkerRota
    /// 미리 맡겨 둘 구간 수입니다. 하나를 더 준비해 워커가 소리를 기다리며 놀지 않게 합니다.
    let ahead: Int

    init(_ workers: [AIWorker]) {
        rota = WorkerRota(workers)
        ahead = min(8, rota.slots + 1)
    }

    func transcribe(audioURL: URL, language: String?) async throws -> WhisperSTTEngine.Output {
        let wav = try await AudioWAVConverter.wavData(from: audioURL)
        do {
            let (heard, note) = try await rota.run { (try await $0.transcribe(wav: wav, language: language), WorkerNote.text(name: $0.name, model: $0.model)) }
            return WhisperSTTEngine.Output(
                text: heard.text,
                language: heard.language ?? VideoLingoLanguageCatalog.detectLanguage(for: heard.text)?.whisperCode,
                confidence: heard.confidence,
                cues: heard.cues,
                retryCount: 0,
                qualityNotes: heard.text.isEmpty
                    ? [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote]
                    : [note]
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VideoLingoError.workerUnavailable(
                "원격 받아쓰기를 하지 못했습니다. \(error.localizedDescription) 워커를 확인하거나 STT를 로컬로 바꾸고 시작/재개를 누르면 이어서 합니다.")
        }
    }
}

/// 번역을 원격으로 고른 작업이 구간을 분산 워커들에 나눠 맡깁니다.
final class RemoteTranslator: Sendable {
    /// 이 구간만 번역하지 못했습니다. 비워 두고 다음 구간으로 넘어갑니다.
    struct Missed: LocalizedError { let errorDescription: String? }

    private let rota: WorkerRota
    private let misses = Mutex(0)
    let ahead: Int

    init(_ workers: [AIWorker]) {
        rota = WorkerRota(workers)
        ahead = min(16, max(1, rota.slots))
    }

    /// 워커의 모델에 말을 거는 주소와, 누가 했는지 남길 표시를 건네받아 일합니다.
    func run<Output: Sendable>(_ work: @Sendable (ExternalLLMClient.Configuration, String) async throws -> Output) async throws -> Output {
        do {
            let output = try await rota.run { worker in
                guard let chat = worker.chat else { throw Missed(errorDescription: "\(worker.name)에 번역 모델이 없습니다.") }
                return try await work(chat, WorkerNote.text(name: worker.name, model: worker.model))
            }
            misses.withLock { $0 = 0 }
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 한 구간만의 문제가 아니면 빈 번역을 쌓지 않고 멈춥니다.
            let many = misses.withLock { $0 += 1; return $0 >= 3 }
            guard many || error is WorkerRota.Unavailable else { throw Missed(errorDescription: error.localizedDescription) }
            throw VideoLingoError.workerUnavailable(
                "원격 번역을 하지 못했습니다. \(error.localizedDescription) 워커를 확인하거나 번역을 로컬로 바꾸고 시작/재개를 누르면 이어서 합니다.")
        }
    }
}
