import Accelerate
import AVFoundation
import Foundation
import VideoLingoCore

/// `AVAssetReader` + `Accelerate(vDSP)` 기반의 순수 네이티브 목소리(화자) 음색 분석 서비스입니다.
/// 영상 오디오에서 발화 구간(VAD)을 감지해 Mel 필터뱅크 + 피치(F0) + 스펙트럼 중심 보이스프린트를 추출합니다.
actor VoiceRecognitionService {
    static let shared = VoiceRecognitionService()

    struct ScanSource: Sendable {
        let path: String
        let duration: TimeInterval
    }

    /// 지정된 영상 목록에서 발화 음색 샘플(`VoiceSample`)을 추출합니다.
    /// 이미 화자 분리(speaker) 태그가 있는 자막이 존재하면 해당 화자 태그를 함께 활용해 정확도를 높입니다.
    func scanVoices(
        sources: [ScanSource],
        transcriptsBySource: [String: [EditableSubtitleCue]] = [:],
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [VoiceSample] {
        guard !sources.isEmpty else { return [] }

        var allSamples: [VoiceSample] = []
        let totalSources = sources.count

        for (sourceIdx, source) in sources.enumerated() {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: source.path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }

            let fileName = url.lastPathComponent
            let baseProgress = Double(sourceIdx) / Double(totalSources)
            let spanProgress = 1.0 / Double(totalSources)

            // 1) 이미 STT 화자 분리(SpeakerKit / Deepgram) 태그가 2명 이상 부여된 자막이 있으면 즉시 활용합니다.
            let cues = transcriptsBySource[source.path] ?? []
            let speakerTags = Set(cues.compactMap { $0.speaker?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            if speakerTags.count >= 2 {
                onProgress?(baseProgress + spanProgress * 0.5, "자막 화자 분리 정보(\(speakerTags.count)명) 불러오는 중…")
                let orderedTags = Array(speakerTags).sorted()
                for cue in cues {
                    guard let tag = cue.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else { continue }
                    // 태그별 직교 임베딩을 부여해 추후 수동/자동 병합·분리도 일관되게 동작하도록 합니다.
                    var oneHot = [Float](repeating: 0, count: max(4, orderedTags.count))
                    if let idx = orderedTags.firstIndex(of: tag) { oneHot[idx] = 1.0 }
                    allSamples.append(VoiceSample(
                        sourcePath: source.path,
                        sourceDuration: max(source.duration, cue.endTime),
                        startTime: cue.startTime,
                        endTime: cue.endTime,
                        averageEnergy: 0.8,
                        estimatedPitchHz: 0,
                        speakerTag: tag,
                        embedding: oneHot
                    ))
                }
                continue
            }

            // 2) 네이티브 PCM 16kHz 모노 추출 + Mel/피치 보이스프린트 분석
            onProgress?(
                baseProgress + spanProgress * 0.1,
                totalSources > 1 ? "[\(sourceIdx + 1)/\(totalSources)] \(fileName) 오디오 추출 중…" : "오디오 트랙 분석 중…"
            )

            let asset = AVURLAsset(url: url)
            let durationSec: TimeInterval
            if source.duration > 0.2 {
                durationSec = source.duration
            } else if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite, cmDur.seconds > 0.1 {
                durationSec = cmDur.seconds
            } else {
                continue
            }

            guard let pcm = try await Self.readMono16kPCM(from: asset), !pcm.isEmpty else { continue }
            try Task.checkCancellation()

            onProgress?(
                baseProgress + spanProgress * 0.55,
                totalSources > 1 ? "[\(sourceIdx + 1)/\(totalSources)] \(fileName) 목소리 특징 추출 중…" : "목소리 음색(보이스프린트) 분석 중…"
            )

            let extracted = Self.extractVoiceSamples(
                from: pcm,
                sampleRate: 16_000,
                sourcePath: source.path,
                sourceDuration: durationSec
            )
            allSamples.append(contentsOf: extracted)
        }

        onProgress?(1.0, "목소리 분석 완료 (\(allSamples.count)개 발화 구간)")
        return allSamples
    }

    // MARK: - AVAssetReader 16kHz Mono Float32 PCM 추출

    private static func readMono16kPCM(from asset: AVURLAsset) async throws -> [Float]? {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = tracks.first else { return nil }

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        // 최대 45분 분량(약 43M float ≈ 170MB)으로 안전하게 상한 설정
        let maxSamples = 16_000 * 60 * 45
        var samples: [Float] = []
        samples.reserveCapacity(16_000 * 60)

        while reader.status == .reading && samples.count < maxSamples {
            try Task.checkCancellation()
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            guard byteLength >= MemoryLayout<Float>.size else { continue }

            var dataPointer: UnsafeMutablePointer<Int8>?
            var lengthAtOffset = 0
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: nil,
                dataPointerOut: &dataPointer
            )
            if status == kCMBlockBufferNoErr, let ptr = dataPointer {
                let floatCount = min(lengthAtOffset / MemoryLayout<Float>.size, maxSamples - samples.count)
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                    samples.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: floatCount))
                }
            }
        }
        return samples
    }

    // MARK: - vDSP 기반 VAD + Log-Mel + Pitch 보이스프린트 추출

    private static func extractVoiceSamples(
        from pcm: [Float],
        sampleRate: Double,
        sourcePath: String,
        sourceDuration: TimeInterval
    ) -> [VoiceSample] {
        let windowSec = 1.6
        let hopSec = 0.8
        let winLen = Int(windowSec * sampleRate)
        let hopLen = Int(hopSec * sampleRate)
        guard pcm.count >= winLen else { return [] }

        // 전체 RMS를 계산해 적응형 발화 감지(VAD) 임계값을 설정합니다.
        var rmsList: [Float] = []
        var offset = 0
        while offset + winLen <= pcm.count {
            var rms: Float = 0
            pcm.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress! + offset, 1, &rms, vDSP_Length(winLen))
            }
            rmsList.append(rms)
            offset += hopLen
        }
        guard !rmsList.isEmpty else { return [] }
        let sortedRMS = rmsList.sorted()
        let noiseFloor = sortedRMS[min(sortedRMS.count - 1, sortedRMS.count / 5)]
        let peakRMS = sortedRMS[max(0, Int(Double(sortedRMS.count - 1) * 0.92))]
        let vadThreshold = max(0.008, noiseFloor * 1.8, peakRMS * 0.14)

        let fftSize = 512
        let log2n = vDSP_Length(9) // 2^9 = 512
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var hann = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&hann, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        let melBands = 18
        let filterBank = buildMelFilterBank(numBands: melBands, fftSize: fftSize, sampleRate: sampleRate, minHz: 85, maxHz: 7400)

        var results: [VoiceSample] = []
        let frameHop = 256
        let maxWindows = 600 // 장시간 영상에서도 빠르게 완료되도록 상한 조절
        let strideStep = max(1, rmsList.count / maxWindows)

        for idx in stride(from: 0, to: rmsList.count, by: strideStep) {
            let rms = rmsList[idx]
            guard rms >= vadThreshold else { continue }
            let startSample = idx * hopLen
            guard startSample + winLen <= pcm.count else { break }

            let slice = Array(pcm[startSample..<(startSample + winLen)])
            let (embedding, pitchHz) = computeVoiceprint(
                window: slice,
                sampleRate: sampleRate,
                fftSize: fftSize,
                frameHop: frameHop,
                log2n: log2n,
                fftSetup: fftSetup,
                hann: hann,
                filterBank: filterBank,
                melBands: melBands
            )
            guard !embedding.isEmpty else { continue }

            let startSec = Double(startSample) / sampleRate
            let endSec = min(sourceDuration, startSec + windowSec)
            results.append(VoiceSample(
                sourcePath: sourcePath,
                sourceDuration: sourceDuration,
                startTime: startSec,
                endTime: endSec,
                averageEnergy: Double(min(1.0, rms / max(0.01, peakRMS))),
                estimatedPitchHz: pitchHz,
                speakerTag: nil,
                embedding: embedding
            ))
        }

        return results
    }

    private static func computeVoiceprint(
        window: [Float],
        sampleRate: Double,
        fftSize: Int,
        frameHop: Int,
        log2n: vDSP_Length,
        fftSetup: FFTSetup,
        hann: [Float],
        filterBank: [[(bin: Int, weight: Float)]],
        melBands: Int
    ) -> ([Float], Double) {
        let halfN = fftSize / 2
        var melMean = [Float](repeating: 0, count: melBands)
        var melSq = [Float](repeating: 0, count: melBands)
        var centroidSum: Float = 0
        var zcrSum: Float = 0
        var frameCount: Float = 0

        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        var mags = [Float](repeating: 0, count: halfN)

        var pos = 0
        while pos + fftSize <= window.count {
            window.withUnsafeBufferPointer { buf in
                vDSP_vmul(buf.baseAddress! + pos, 1, hann, 1, &windowed, 1, vDSP_Length(fftSize))
            }

            // Zero-crossing rate
            var crossings: Float = 0
            for k in 1..<fftSize {
                if (windowed[k] >= 0) != (windowed[k - 1] >= 0) { crossings += 1 }
            }
            zcrSum += crossings / Float(fftSize)

            // Real FFT
            real.withUnsafeMutableBufferPointer { rPtr in
                imag.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                }
            }

            // Spectral centroid
            var magSum: Float = 1e-6
            var weightedBin: Float = 0
            for b in 1..<halfN {
                let m = sqrt(mags[b])
                magSum += m
                weightedBin += m * Float(b)
            }
            centroidSum += (weightedBin / magSum) / Float(halfN)

            // Log Mel energies
            for band in 0..<melBands {
                var energy: Float = 1e-7
                for (bin, w) in filterBank[band] {
                    energy += mags[bin] * w
                }
                let logE = log10(energy)
                melMean[band] += logE
                melSq[band] += logE * logE
            }

            frameCount += 1
            pos += frameHop
        }

        guard frameCount > 0 else { return ([], 0) }
        for b in 0..<melBands {
            melMean[b] /= frameCount
            let variance = max(0, melSq[b] / frameCount - melMean[b] * melMean[b])
            melSq[b] = sqrt(variance)
        }

        // Cepstral-like mean subtraction to reduce mic/room volume bias
        let avgMel = melMean.reduce(0, +) / Float(melBands)
        let centeredMel = melMean.map { $0 - avgMel }

        // Autocorrelation 기반 기본 주파수(Pitch F0: 75Hz ~ 380Hz) 추정
        let pitchHz = estimatePitch(window: window, sampleRate: sampleRate)
        let normPitch = Float(min(1.0, max(0.0, (pitchHz - 75.0) / 305.0))) * 2.2
        let normCentroid = (centroidSum / frameCount) * 2.0
        let normZCR = (zcrSum / frameCount) * 2.0

        var feature: [Float] = []
        feature.reserveCapacity(melBands * 2 + 3)
        feature.append(contentsOf: centeredMel)
        feature.append(contentsOf: melSq.map { $0 * 0.65 })
        feature.append(normPitch)
        feature.append(normCentroid)
        feature.append(normZCR)
        return (feature, pitchHz)
    }

    private static func estimatePitch(window: [Float], sampleRate: Double) -> Double {
        let minLag = max(1, Int(sampleRate / 380.0)) // ~42
        let maxLag = min(window.count / 3, Int(sampleRate / 75.0)) // ~213
        guard maxLag > minLag else { return 0 }
        let n = min(2048, window.count - maxLag)
        guard n > 128 else { return 0 }

        var energy0: Float = 1e-6
        window.withUnsafeBufferPointer { buf in
            vDSP_dotpr(buf.baseAddress!, 1, buf.baseAddress!, 1, &energy0, vDSP_Length(n))
        }

        var bestLag = 0
        var bestCorr: Float = 0.25
        for lag in minLag...maxLag {
            var dot: Float = 0
            window.withUnsafeBufferPointer { buf in
                vDSP_dotpr(buf.baseAddress!, 1, buf.baseAddress! + lag, 1, &dot, vDSP_Length(n))
            }
            let norm = dot / energy0
            if norm > bestCorr {
                bestCorr = norm
                bestLag = lag
            }
        }
        return bestLag > 0 ? sampleRate / Double(bestLag) : 0
    }

    private static func buildMelFilterBank(
        numBands: Int,
        fftSize: Int,
        sampleRate: Double,
        minHz: Double,
        maxHz: Double
    ) -> [[(bin: Int, weight: Float)]] {
        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (pow(10.0, mel / 2595.0) - 1.0) }

        let lowMel = hzToMel(minHz)
        let highMel = hzToMel(maxHz)
        let points = (0...(numBands + 1)).map { i -> Int in
            let mel = lowMel + (highMel - lowMel) * Double(i) / Double(numBands + 1)
            let hz = melToHz(mel)
            return min(fftSize / 2 - 1, max(1, Int((hz * Double(fftSize) / sampleRate).rounded())))
        }

        var bank: [[(bin: Int, weight: Float)]] = []
        for b in 0..<numBands {
            let left = points[b]
            let center = max(left + 1, points[b + 1])
            let right = max(center + 1, points[b + 2])
            var weights: [(Int, Float)] = []
            for k in left..<center {
                let w = Float(k - left) / Float(max(1, center - left))
                if w > 0 { weights.append((k, w)) }
            }
            for k in center...min(right, fftSize / 2 - 1) {
                let w = Float(right - k) / Float(max(1, right - center))
                if w > 0 { weights.append((k, w)) }
            }
            bank.append(weights)
        }
        return bank
    }
}
