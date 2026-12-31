import AVFoundation
import CoreML
import VideoLingoCore

/// 대사마다 목소리 특징을 뽑습니다. 화자 나누기가 내려받아 둔 모델을 쓰고 원본은 읽기만 합니다.
actor VoicePrints {
    static let shared = VoicePrints()
    /// 인물 뱅크에 성문을 남길 때 쓰는 모델 이름입니다.
    static let model = "pyannote-v3"
    private static let rate = 16_000

    private struct Models {
        let sound, voice: MLModel
        let samples, slots, frames: Int
        let maskShape: [NSNumber]
        let soundType, maskType: MLMultiArrayDataType
    }

    static var folder: URL? { (try? AppPaths())?.models.appending(path: "models/argmaxinc/speakerkit-coreml/speaker_embedder/pyannote-v3/W8A16") }
    static var isReady: Bool {
        folder.map { folder in ["SpeakerEmbedderPreprocessor", "SpeakerEmbedder"].allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0 + ".mlmodelc").path) } } ?? false
    }

    private static func load() async throws -> Models {
        guard isReady, let folder else {
            throw VideoLingoError.modelUnavailable(String(localized: "목소리를 구별하는 모델이 아직 없습니다. 번역 모드에서 ‘화자 나누기’를 한 번 실행하면 준비됩니다."))
        }
        let slow = MLModelConfiguration(), fast = MLModelConfiguration()
        slow.computeUnits = .cpuOnly
        fast.computeUnits = .cpuAndGPU
        let sound = try await MLModel.load(contentsOf: folder.appending(path: "SpeakerEmbedderPreprocessor.mlmodelc"), configuration: slow)
        let voice = try await MLModel.load(contentsOf: folder.appending(path: "SpeakerEmbedder.mlmodelc"), configuration: fast)
        guard let wave = sound.modelDescription.inputDescriptionsByName["waveforms"]?.multiArrayConstraint, wave.shape.count == 2,
              let mask = voice.modelDescription.inputDescriptionsByName["speaker_masks"]?.multiArrayConstraint, mask.shape.count == 3
        else { throw VideoLingoError.modelUnavailable(String(localized: "목소리를 구별하는 모델을 읽지 못했습니다.")) }
        return Models(sound: sound, voice: voice, samples: wave.shape[1].intValue, slots: mask.shape[1].intValue, frames: mask.shape[2].intValue,
                      maskShape: mask.shape, soundType: wave.dataType, maskType: mask.dataType)
    }

    /// 워커의 성문 모델로 `prints(of:spans:)`와 같은 일을 합니다. 대사마다 가운데 6초까지만 보냅니다.
    static func prints(of url: URL, spans: [(start: Double, end: Double)], on server: VoiceprintServer) async throws -> [[Float]] {
        guard !spans.isEmpty else { return [] }
        let (source, rescued) = try await readable(url, spans)
        defer { if let rescued { try? FileManager.default.removeItem(at: rescued) } }
        var result: [[Float]] = []
        for from in stride(from: 0, to: spans.count, by: VoiceprintServer.batch) {
            var clips: [Data] = []
            for span in spans[from..<min(spans.count, from + VoiceprintServer.batch)] {
                try Task.checkCancellation()
                let length = min(VoiceprintServer.seconds, max(0.1, span.end - span.start)), start = max(0, (span.start + span.end - length) / 2)
                let heard = try await read(source, from: start, length: length).map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
                clips.append(heard.withUnsafeBufferPointer { Data(buffer: $0) })
            }
            result += try await server.prints(clips)
        }
        return result
    }

    /// macOS가 못 읽는 소리는 ffmpeg로 한 번만 꺼냅니다. 꺼낸 파일은 부른 쪽이 지웁니다.
    private static func readable(_ url: URL, _ spans: [(start: Double, end: Double)]) async throws -> (source: URL, rescued: URL?) {
        if (try? await read(url, from: max(0, spans[0].start), length: 1)) != nil { return (url, nil) }
        let file = FileManager.default.temporaryDirectory.appending(path: "voice-prints-\(UUID().uuidString).m4a")
        do { try await AudioRescue.extract(from: url, start: 0, duration: (spans.map(\.end).max() ?? 0) + 1, to: file) } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return (file, file)
    }

    /// `spans`의 순서대로 특징을 돌려줍니다. 듣지 못한 대사는 빈 배열입니다.
    func prints(of url: URL, spans: [(start: Double, end: Double)], progress: @MainActor (Double) -> Void) async throws -> [[Float]] {
        guard !spans.isEmpty else { return [] }
        let models = try await Self.load()
        let window = Double(models.samples) / Double(Self.rate)
        let (source, rescued) = try await Self.readable(url, spans)
        defer { if let rescued { try? FileManager.default.removeItem(at: rescued) } }
        var result = [[Float]](repeating: [], count: spans.count)
        let order = spans.indices.sorted { spans[$0].start < spans[$1].start }
        var next = 0
        while next < order.count {
            try Task.checkCancellation()
            // 창 하나에 든 대사를 한 번에 듣습니다.
            let start = max(0, spans[order[next]].start - 0.2)
            var part: [Int] = []
            while next < order.count, part.count < models.slots, part.isEmpty || spans[order[next]].end <= start + window { part.append(order[next]); next += 1 }
            let heard = try await Self.read(source, from: start, length: window)
            for (index, print) in zip(part, try await Self.prints(heard, part.map { (spans[$0].start - start, spans[$0].end - start) }, window: window, models)) { result[index] = print }
            await progress(Double(next) / Double(order.count))
        }
        return result
    }

    private static func prints(_ sound: [Float], _ spans: [(Double, Double)], window: Double, _ models: Models) async throws -> [[Float]] {
        let wave = try MLMultiArray(shape: [1, NSNumber(value: models.samples)], dataType: models.soundType)
        for i in 0..<models.samples { wave[i] = NSNumber(value: i < sound.count ? sound[i] : 0) }
        let mask = try MLMultiArray(shape: models.maskShape, dataType: models.maskType)
        for i in 0..<mask.count { mask[i] = 0 }
        for (slot, span) in spans.enumerated() {
            let from = min(models.frames - 1, max(0, Int(span.0 / window * Double(models.frames))))
            for frame in from..<max(from + 1, min(models.frames, Int(span.1 / window * Double(models.frames)) + 1)) { mask[[0, slot, frame] as [NSNumber]] = 1 }
        }
        let first = try await models.sound.prediction(from: MLDictionaryFeatureProvider(dictionary: ["waveforms": wave]))
        guard let features = first.featureValue(for: "preprocessor_output_1")?.multiArrayValue else { throw VideoLingoError.modelUnavailable(String(localized: "목소리를 구별하는 모델을 읽지 못했습니다.")) }
        let second = try await models.voice.prediction(from: MLDictionaryFeatureProvider(dictionary: ["speaker_masks": mask, "preprocessor_output_1": features]))
        guard let out = second.featureValue(for: "speaker_embeddings")?.multiArrayValue, out.shape.count == 3 else { throw VideoLingoError.modelUnavailable(String(localized: "목소리를 구별하는 모델을 읽지 못했습니다.")) }
        return spans.indices.map { slot in
            // 아무 소리도 없는 대사는 특징이 없습니다.
            let from = Int(spans[slot].0 * Double(rate)), to = min(sound.count, Int(spans[slot].1 * Double(rate)))
            guard from < to, sound[max(0, from)..<to].contains(where: { abs($0) > 0.003 }) else { return [] }
            let print = (0..<out.shape[2].intValue).map { out[[0, slot, $0] as [NSNumber]].floatValue }
            return print.allSatisfy(\.isFinite) ? print : []
        }
    }

    /// 16kHz 모노 소리입니다. 소리가 늦게 시작하면 앞을 무음으로 채워 시각을 맞춥니다.
    private static func read(_ url: URL, from start: Double, length: Double) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw VideoLingoError.mediaHasNoAudio }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
        ])
        output.alwaysCopiesSampleData = false
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000), duration: CMTime(seconds: length, preferredTimescale: 48_000))
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? VideoLingoError.mediaHasNoAudio }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let gap = Int((CMSampleBufferGetPresentationTimeStamp(buffer).seconds - start) * Double(rate)) - samples.count
            if gap > rate / 20, gap < Int(length * Double(rate)) { samples.append(contentsOf: repeatElement(0, count: gap)) }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size, at = samples.count
            guard count > 0 else { continue }
            samples.append(contentsOf: repeatElement(0, count: count))
            _ = samples.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress! + at * 4) }
        }
        guard reader.status == .completed else { throw reader.error ?? VideoLingoError.mediaHasNoAudio }
        return samples
    }
}

/// 목소리를 구별하는 성문 모델(ReDimNet2)이 켜진 분산 워커입니다. tools/RemoteWorker/voiceprint_server.py와 짝입니다.
struct VoiceprintServer: Sendable {
    static let model = "redimnet2-b6"
    /// 서버가 한 번에 받는 조각은 32개, 12초까지입니다.
    static let batch = 16
    static let seconds = 6.0

    let name: String
    let baseURL: URL
    let token: String

    /// 16kHz 모노 16비트 소리마다 성문 하나를 돌려줍니다. 소리가 없으면 빈 배열입니다.
    func prints(_ clips: [Data]) async throws -> [[Float]] {
        struct Reply: Decodable { let prints: [[Float]] }
        // 처음에는 서버가 모델을 올리느라 오래 걸립니다.
        var request = URLRequest(url: baseURL.appending(path: "v1/audio/voiceprints"), timeoutInterval: 130)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(["clips": clips])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let prints = try JSONDecoder().decode(Reply.self, from: data).prints
        guard prints.count == clips.count, prints.allSatisfy({ ($0.isEmpty || $0.count == 192) && $0.allSatisfy(\.isFinite) }) else { throw URLError(.cannotParseResponse) }
        return prints
    }
}
