import AppKit
import AVFoundation
import CoreML
import Foundation
import ImageIO
import VideoLingoCore
import Vision

/// 고정밀 인물 얼굴 인식 스캐너:
/// 1) `VNDetectFaceLandmarksRequest` + `VNDetectFaceCaptureQualityRequest`로 5점 랜드마크·포즈(yaw/roll)·화질 동시 측정
/// 2) 눈 수평 정렬(Affine Rotation) + 배경 제거 내부 얼굴 크롭(Canonical Face Chip)
/// 3) 좌우 반전 TTA(Horizontal-Flip Test-Time Augmentation) + 선택적 CoreML ArcFace/MobileFaceNet 또는 눈·입 정렬 Vision 하이브리드 임베딩
actor PersonRecognitionService {
    static let shared = PersonRecognitionService()

    struct ScanSource: Sendable {
        let path: String
        let duration: TimeInterval
        /// 살펴볼 원본 구간. 없으면 원본 전체입니다.
        var ranges: [ClosedRange<Double>]? = nil
    }

    private var cachedCoreMLModel: VNCoreMLModel?
    private var cachedCoreMLModelName: String?
    private var didAttemptCoreMLLoad = false
    /// 마지막 스캔에서 한 장도 읽지 못한 영상 파일 이름.
    private(set) var unreadableSources: [String] = []

    /// 새 CoreML 얼굴 모델 설치/변경/삭제 시 캐시를 초기화합니다.
    func reloadCoreMLFaceModel() {
        cachedCoreMLModel = nil
        cachedCoreMLModelName = nil
        didAttemptCoreMLLoad = false
    }

    /// 현재 활성화된 얼굴 인식 백엔드 이름을 반환합니다.
    func activeBackendName() -> String {
        _ = loadCoreMLFaceModelIfAvailable()
        if let name = cachedCoreMLModelName {
            return "CoreML (\(name))"
        }
        return "정렬 Vision+랜드마크"
    }

    /// `Application Support/VideoLingo/FaceModels/` 또는 앱 번들에 AdaFace/ArcFace/EdgeFace/MobileFaceNet CoreML 모델이 있으면 자동 로드합니다.
    private func loadCoreMLFaceModelIfAvailable() -> VNCoreMLModel? {
        if didAttemptCoreMLLoad { return cachedCoreMLModel }
        didAttemptCoreMLLoad = true

        let supportDir = URL.applicationSupportDirectory
            .appending(path: "VideoLingo/FaceModels", directoryHint: .isDirectory)
        let preferredName = UserDefaults.standard.string(forKey: FaceModelManager.activeModelNameKey) ?? ""

        var candidateNames: [String] = []
        if !preferredName.isEmpty {
            candidateNames.append(preferredName)
        }
        candidateNames.append(contentsOf: ["AdaFace", "w600k_r50", "ArcFace", "EdgeFace", "w600k_mbf", "MobileFaceNet", "FaceNet"])

        // FaceModels 폴더에 사용자가 넣은 임의의 .mlmodelc/.mlpackage도 자동 발견
        if let entries = try? FileManager.default.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for entry in entries where ["mlmodelc", "mlpackage", "mlmodel"].contains(entry.pathExtension.lowercased()) {
                let stem = entry.deletingPathExtension().lastPathComponent
                if !candidateNames.contains(stem) {
                    candidateNames.append(stem)
                }
            }
        }

        if !candidateNames.contains("SFace") { candidateNames.append("SFace") }
        var candidateURLs: [(name: String, url: URL)] = []
        for name in candidateNames {
            candidateURLs.append((name, supportDir.appending(path: "\(name).mlmodelc")))
            candidateURLs.append((name, supportDir.appending(path: "\(name).mlpackage")))
            candidateURLs.append((name, supportDir.appending(path: "\(name).mlmodel")))
            if let bundled = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                candidateURLs.append((name, bundled))
            }
        }

        let config = MLModelConfiguration()
        config.computeUnits = .all

        for item in candidateURLs where FileManager.default.fileExists(atPath: item.url.path) {
            do {
                let compiledURL: URL
                if item.url.pathExtension == "mlpackage" || item.url.pathExtension == "mlmodel" {
                    compiledURL = try MLModel.compileModel(at: item.url)
                } else {
                    compiledURL = item.url
                }
                let mlModel = try MLModel(contentsOf: compiledURL, configuration: config)
                let vnModel = try VNCoreMLModel(for: mlModel)
                cachedCoreMLModel = vnModel
                cachedCoreMLModelName = item.name
                return vnModel
            } catch {
                continue
            }
        }
        return nil
    }

    /// 지정된 영상 목록에서 정렬·정규화된 얼굴 샘플을 추출합니다.
    func scanFaces(
        sources: [ScanSource],
        maxFramesPerSource: Int = 200,
        rangeStep: TimeInterval = 0.8,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [FaceSample] {
        unreadableSources = []
        guard !sources.isEmpty else { return [] }

        let coreMLModel = loadCoreMLFaceModelIfAvailable()
        let useSFace = cachedCoreMLModelName == "SFace"
        let backendTag = cachedCoreMLModelName.map { "CoreML · \($0)" } ?? "정렬 Vision+랜드마크"

        var allSamples: [FaceSample] = []
        let totalSources = sources.count

        for (sourceIdx, source) in sources.enumerated() {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: source.path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                unreadableSources.append(url.lastPathComponent)
                continue
            }

            let asset = AVURLAsset(url: url)
            let loadedDuration: TimeInterval
            if source.duration > 0.2 {
                loadedDuration = source.duration
            } else if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite, cmDur.seconds > 0.1 {
                loadedDuration = cmDur.seconds
            } else {
                continue
            }

            let timestamps = source.ranges.map { PersonIndex.sampleTimes(ranges: $0, step: rangeStep).filter { $0 < loadedDuration } }
                ?? Self.sampleTimestamps(for: loadedDuration, maxFrames: maxFramesPerSource)
            guard !timestamps.isEmpty else { continue }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1280, height: 720)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

            let fileName = url.lastPathComponent
            let baseProgress = Double(sourceIdx) / Double(totalSources)
            let spanProgress = 1.0 / Double(totalSources)

            // VP9·hev1·MKV처럼 AVFoundation이 못 푸는 영상은 FFmpeg로 읽습니다. 몇 장씩 미리 뽑아 기다림을 줄입니다.
            var useFFmpeg = false
            var ahead: [Int: CGImage] = [:]
            var readFrames = 0
            defer { if readFrames == 0 { unreadableSources.append(fileName) } }

            for (frameIdx, ts) in timestamps.enumerated() {
                try Task.checkCancellation()
                let frameFraction = Double(frameIdx + 1) / Double(timestamps.count)
                let overall = baseProgress + frameFraction * spanProgress
                onProgress?(
                    overall,
                    totalSources > 1
                        ? "[\(sourceIdx + 1)/\(totalSources)] \(fileName) · \(frameIdx + 1)/\(timestamps.count) (\(backendTag))"
                        : "얼굴 정렬·인식 중… (\(frameIdx + 1)/\(timestamps.count) · \(backendTag))"
                )

                let cmTime = CMTime(seconds: ts, preferredTimescale: 600)
                var frame: CGImage?
                if !useFFmpeg {
                    frame = try? await Self.copyFrame(generator: generator, at: cmTime)
                    if frame == nil, readFrames == 0 { useFFmpeg = true }
                }
                if frame == nil {
                    if useFFmpeg, ahead[frameIdx] == nil, frameIdx % Self.ffmpegBatch == 0 || readFrames == 0 {
                        let end = min(timestamps.count, (frameIdx / Self.ffmpegBatch + 1) * Self.ffmpegBatch)
                        ahead = await Self.ffmpegFrames(url: url, times: (frameIdx..<end).map { ($0, timestamps[$0]) })
                    } else if !useFFmpeg {
                        ahead = await Self.ffmpegFrames(url: url, times: [(frameIdx, ts)])
                    }
                    frame = ahead.removeValue(forKey: frameIdx)
                }
                guard let cgImage = frame else { continue }
                readFrames += 1

                let detected = Self.extractFaces(
                    from: cgImage,
                    sourcePath: source.path,
                    sourceDuration: loadedDuration,
                    timestamp: ts,
                    coreMLModel: coreMLModel, useSFace: useSFace
                )
                allSamples.append(contentsOf: detected)
            }
        }

        onProgress?(1.0, "얼굴 분석 완료 (\(allSamples.count)개 정렬 샘플 · \(backendTag))")
        return allSamples
    }

    private static func sampleTimestamps(for duration: TimeInterval, maxFrames: Int) -> [TimeInterval] {
        guard duration > 0.2 else { return [] }
        let cap = max(12, maxFrames)
        let preferredStep: TimeInterval
        if duration <= 90 {
            preferredStep = 0.8
        } else if duration <= 360 {
            preferredStep = 1.2
        } else {
            preferredStep = max(1.8, duration / Double(cap))
        }
        let step = max(preferredStep, duration / Double(cap))
        var times: [TimeInterval] = []
        var t: TimeInterval = min(0.25, duration * 0.1)
        while t < duration - 0.1 && times.count < cap {
            times.append(t)
            t += step
        }
        if times.isEmpty {
            times.append(duration * 0.5)
        }
        return times
    }

    /// 화면 한 장(가로 1280까지). AVFoundation이 못 푸는 영상은 FFmpeg로 읽습니다.
    /// `exact`가 아니면 가까운 키프레임을 돌려줄 수 있습니다.
    static func frame(url: URL, at seconds: TimeInterval, exact: Bool = false) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        if exact {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }
        if let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image { return image }
        return await ffmpegFrames(url: url, times: [(0, seconds)])[0]
    }

    private static let ffmpegBatch = 4

    private static func ffmpegFrames(url: URL, times: [(index: Int, time: TimeInterval)]) async -> [Int: CGImage] {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else { return [:] }
        return await withTaskGroup(of: (Int, CGImage?).self) { group in
            for item in times {
                group.addTask(priority: .utility) { (item.index, ffmpegFrame(ffmpeg, url: url, at: item.time)) }
            }
            var out: [Int: CGImage] = [:]
            for await (index, image) in group { out[index] = image }
            return out
        }
    }

    private static func ffmpegFrame(_ ffmpeg: URL, url: URL, at seconds: TimeInterval) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-v", "error", "-nostdin", "-ss", String(format: "%.3f", max(0, seconds)), "-i", url.path(percentEncoded: false),
                             "-frames:v", "1", "-an", "-vf", "scale='min(1280,iw)':-2", "-f", "image2pipe", "-c:v", "bmp", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func copyFrame(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage? {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, error in
                if let image {
                    continuation.resume(returning: image)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - 5점 랜드마크 정렬 + 포즈/화질 필터 + Flip-TTA 임베딩 추출

    private static func extractFaces(
        from cgImage: CGImage,
        sourcePath: String,
        sourceDuration: TimeInterval,
        timestamp: TimeInterval,
        coreMLModel: VNCoreMLModel?, useSFace: Bool,
        chosenByUser: Bool = false
    ) -> [FaceSample] {
        let landmarksReq = VNDetectFaceLandmarksRequest()
        let qualityReq = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([landmarksReq, qualityReq])
        } catch {
            return []
        }

        guard let faces = landmarksReq.results, !faces.isEmpty else { return [] }
        let qualityObservations = qualityReq.results ?? []
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        guard imgW > 16, imgH > 16 else { return [] }

        var samples: [FaceSample] = []
        for face in faces {
            let box = face.boundingBox
            let area = Double(box.width * box.height)
            guard area >= 0.0025 else { continue }

            // 포즈(Yaw) 및 캡처 품질 필터링: 심한 측면(45° 초과)이나 극저화질 블러 얼굴은 클러스터 오염을 막기 위해 제외
            let yawRad = face.yaw?.doubleValue ?? 0
            if !chosenByUser, abs(yawRad) > 0.80 { continue }

            let quality = matchedCaptureQuality(for: box, in: qualityObservations)
            if !chosenByUser, quality < 0.14 { continue }

            // 1) UI 아바타용 자연스러운 여백(22%) 썸네일 크롭
            let thumbCG = cropNaturalThumbnail(from: cgImage, box: box)
            let thumbData = thumbCG.flatMap { encodeThumbnailJPEG($0, maxDimension: 320) }

            // 2) 임베딩 전용: 눈 수평 정렬 + 배경 제거 내부 얼굴 칩 (Canonical Aligned Face Chip)
            // 3) Horizontal-Flip TTA (원본 + 좌우 반전 평균으로 좌우 조명/각도 편향 제거)
            let embedding: [Float]?
            if let coreMLModel {
                guard let chip = useSFace
                    ? alignOnEyesAndMouth(from: cgImage, face: face, outputSize: 112)
                    : alignAndCropCanonicalFace(from: cgImage, face: face, outputSize: 112) else { continue }
                embedding = computeCoreMLFaceEmbeddingTTA(for: chip, model: coreMLModel)
            } else {
                guard let chip = alignOnEyesAndMouth(from: cgImage, face: face, outputSize: 224) else { continue }
                embedding = computeVisionFeaturePrintTTA(for: chip)
            }

            guard let embedding, !embedding.isEmpty else { continue }

            samples.append(FaceSample(
                sourcePath: sourcePath,
                sourceDuration: sourceDuration,
                timestamp: timestamp,
                faceCenterX: Double(box.midX),
                faceCenterY: Double(box.midY),
                faceArea: area,
                yawRadians: yawRad,
                captureQuality: quality,
                embedding: embedding,
                thumbnailJPEGData: thumbData
            ))
        }
        return samples
    }

    private static func matchedCaptureQuality(for box: CGRect, in qualityList: [VNFaceObservation]) -> Double {
        var bestIoU: CGFloat = 0
        var bestQ: Double = 0.5
        for qObs in qualityList {
            let inter = box.intersection(qObs.boundingBox)
            guard !inter.isNull else { continue }
            let interArea = inter.width * inter.height
            let unionArea = box.width * box.height + qObs.boundingBox.width * qObs.boundingBox.height - interArea
            let iou = unionArea > 0 ? interArea / unionArea : 0
            if iou > bestIoU {
                bestIoU = iou
                bestQ = Double(qObs.faceCaptureQuality ?? 0.5)
            }
        }
        return bestQ
    }

    private static func cropNaturalThumbnail(from cgImage: CGImage, box: CGRect) -> CGImage? {
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let marginW = box.width * 0.24
        let marginH = box.height * 0.24
        let normX = max(0, box.minX - marginW)
        let normYTop = max(0, (1.0 - box.maxY) - marginH)
        let normW = min(1.0 - normX, box.width + marginW * 2)
        let normH = min(1.0 - normYTop, box.height + marginH * 2)
        let rect = CGRect(
            x: (normX * imgW).rounded(.down),
            y: (normYTop * imgH).rounded(.down),
            width: max(24, (normW * imgW).rounded(.up)),
            height: max(24, (normH * imgH).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard rect.width >= 20, rect.height >= 20 else { return nil }
        return cgImage.cropping(to: rect)
    }

    /// 눈 중심선 각도로 얼굴을 수평 정렬하고 배경·의상 노이즈를 제거한 정사각 내부 얼굴 칩을 생성합니다.
    private static func alignAndCropCanonicalFace(from cgImage: CGImage, face: VNFaceObservation, outputSize: Int) -> CGImage? {
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let box = face.boundingBox

        // 눈 수평 각도(라디안) 계산: 좌/우 눈 랜드마크 중심 우선, 없으면 Vision roll 폴백
        var rollAngle: CGFloat = CGFloat(face.roll?.doubleValue ?? 0)
        if let leftEye = face.landmarks?.leftEye?.normalizedPoints,
           let rightEye = face.landmarks?.rightEye?.normalizedPoints,
           !leftEye.isEmpty, !rightEye.isEmpty {
            let lCenter = averagePoint(leftEye)
            let rCenter = averagePoint(rightEye)
            let dx = (rCenter.x - lCenter.x) * box.width * imgW
            let dy = (rCenter.y - lCenter.y) * box.height * imgH
            if hypot(dx, dy) > 4 {
                rollAngle = atan2(dy, dx)
            }
        }

        // Vision 좌표(좌하단 원점) 기준 얼굴 중심 및 배경 제거 타이트 크기 (폭/높이의 92% 내부 얼굴 영역)
        let faceCenterX = box.midX * imgW
        let faceCenterY = box.midY * imgH
        let faceSpan = max(box.width * imgW, box.height * imgH) * 0.94
        guard faceSpan >= 20 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outputSize,
            height: outputSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        let half = CGFloat(outputSize) * 0.5
        let scale = CGFloat(outputSize) / faceSpan

        // 캔버스 중심으로 이동 → 눈 수평 역회전 → 스케일 → 얼굴 중심을 원점에 맞춰 원본 이미지 그리기
        ctx.translateBy(x: half, y: half)
        ctx.rotate(by: -rollAngle)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -faceCenterX, y: -faceCenterY)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))

        return ctx.makeImage()
    }

    /// 눈과 입의 위치·크기를 똑같이 맞춘 정사각 얼굴입니다. 얼굴 상자만 보고 자르면 크기와 위치가 흔들려
    /// 범용 특징값(FeaturePrint)이 서로 다른 사람을 같은 사람으로 보는 일이 많습니다.
    private static func alignOnEyesAndMouth(from cgImage: CGImage, face: VNFaceObservation, outputSize: Int) -> CGImage? {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        guard let left = face.landmarks?.leftEye?.pointsInImage(imageSize: size), !left.isEmpty,
              let right = face.landmarks?.rightEye?.pointsInImage(imageSize: size), !right.isEmpty,
              let lips = face.landmarks?.outerLips?.pointsInImage(imageSize: size), !lips.isEmpty
        else { return alignAndCropCanonicalFace(from: cgImage, face: face, outputSize: outputSize) }
        let l = averagePoint(left), r = averagePoint(right), mouth = averagePoint(lips)
        let eyes = CGPoint(x: (l.x + r.x) / 2, y: (l.y + r.y) / 2)
        // 옆얼굴은 눈 사이가 좁아지므로 눈–입 거리와 견줘 큰 쪽을 씁니다.
        let eyeDistance = hypot(r.x - l.x, r.y - l.y)
        let mouthDistance = hypot(mouth.x - eyes.x, mouth.y - eyes.y)
        // SFace 112px template: eye midpoint (56, 52 from top), lips (56, 92).
        let span = outputSize == 112 ? 112 * max(eyeDistance / 35.2, mouthDistance / 40)
            : max(eyeDistance, mouthDistance) * 3.4
        guard span >= 20, let ctx = CGContext(
            data: nil, width: outputSize, height: outputSize, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(outputSize) / 2, y: outputSize == 112 ? 60 : CGFloat(outputSize) / 2)
        let dx = r.x - l.x, dy = r.y - l.y
        ctx.rotate(by: -atan2(dx < 0 ? -dy : dy, abs(dx)))
        ctx.scaleBy(x: CGFloat(outputSize) / span, y: CGFloat(outputSize) / span)
        if outputSize == 112 {
            ctx.translateBy(x: -eyes.x, y: -eyes.y)
        } else {
            ctx.translateBy(x: -(eyes.x * 0.55 + mouth.x * 0.45), y: -(eyes.y * 0.55 + mouth.y * 0.45))
        }
        ctx.draw(cgImage, in: CGRect(origin: .zero, size: size))
        return ctx.makeImage()
    }

    private static func flipHorizontal(_ cgImage: CGImage) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func averagePoint(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        let sx = points.reduce(CGFloat(0)) { $0 + $1.x }
        let sy = points.reduce(CGFloat(0)) { $0 + $1.y }
        return CGPoint(x: sx / CGFloat(points.count), y: sy / CGFloat(points.count))
    }

    // MARK: - CoreML ArcFace / MobileFaceNet (TTA)

    private static func computeCoreMLFaceEmbeddingTTA(for chip: CGImage, model: VNCoreMLModel) -> [Float]? {
        guard let emb1 = runCoreMLFaceModel(on: chip, model: model) else { return nil }
        if let flipped = flipHorizontal(chip),
           let emb2 = runCoreMLFaceModel(on: flipped, model: model),
           emb1.count == emb2.count {
            let avg = zip(emb1, emb2).map { ($0 + $1) * 0.5 }
            return PersonStoryEngine.l2Normalize(avg)
        }
        return PersonStoryEngine.l2Normalize(emb1)
    }

    private static func runCoreMLFaceModel(on chip: CGImage, model: VNCoreMLModel) -> [Float]? {
        let req = VNCoreMLRequest(model: model)
        req.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: chip, options: [:])
        do {
            try handler.perform([req])
            guard let obs = req.results?.first as? VNCoreMLFeatureValueObservation,
                  let multiArray = obs.featureValue.multiArrayValue
            else { return nil }
            let count = multiArray.count
            guard count > 0 else { return nil }
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                out[i] = multiArray[i].floatValue
            }
            return out
        } catch {
            return nil
        }
    }

    // MARK: - 정렬 Vision FeaturePrint (TTA)

    private static func computeVisionFeaturePrintTTA(for chip: CGImage) -> [Float]? {
        guard let emb1 = computeFeaturePrint(for: chip) else { return nil }
        if let flipped = flipHorizontal(chip),
           let emb2 = computeFeaturePrint(for: flipped),
           emb1.count == emb2.count {
            let avg = zip(emb1, emb2).map { ($0 + $1) * 0.5 }
            return PersonStoryEngine.l2Normalize(avg)
        }
        return PersonStoryEngine.l2Normalize(emb1)
    }

    private static func computeFeaturePrint(for faceImage: CGImage) -> [Float]? {
        let req = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: faceImage, options: [:])
        do {
            try handler.perform([req])
            guard let observation = req.results?.first as? VNFeaturePrintObservation else {
                return nil
            }
            let count = observation.elementCount
            guard count > 0 else { return nil }
            let rawData = observation.data
            if observation.elementType == .float, rawData.count >= count * MemoryLayout<Float>.size {
                return rawData.withUnsafeBytes { buffer in
                    let floats = buffer.bindMemory(to: Float.self)
                    return Array(floats.prefix(count))
                }
            } else if observation.elementType == .double, rawData.count >= count * MemoryLayout<Double>.size {
                return rawData.withUnsafeBytes { buffer in
                    let doubles = buffer.bindMemory(to: Double.self)
                    return doubles.prefix(count).map { Float($0) }
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func encodeThumbnailJPEG(_ cgImage: CGImage, maxDimension: CGFloat) -> Data? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(w, h))
        let targetSize = NSSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        let nsImage = NSImage(cgImage: cgImage, size: targetSize)
        guard let tiff = nsImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff)
        else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}


extension PersonRecognitionService {
    enum Photo: Sendable {
        case file(URL)
        case clipboard(Data)
        case frame(CGImage)
    }

    struct Reference: Identifiable, Sendable {
        let sample: FaceSample
        let backend: String
        var id: UUID { sample.id }
    }

    /// Decode a bounded, EXIF-oriented image without writing the query or its path to the index.
    private func decode(_ input: Photo) -> CGImage? {
        let source: CGImageSource?
        switch input {
        case .frame(let image):
            return image
        case .file(let url):
            guard url.isFileURL else { return nil }
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        case .clipboard(let data):
            source = CGImageSourceCreateWithData(data as CFData, nil)
        }
        guard let source else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary)
    }

    func references(_ input: Photo) throws -> [Reference] {
        guard let image = decode(input) else {
            throw VideoLingoError.modelUnavailable("사진을 열 수 없습니다. JPG, PNG 또는 HEIC 파일을 선택해 주세요.")
        }
        let backend = activeBackendName()
        func faces(chosenByUser: Bool) -> [FaceSample] {
            Self.extractFaces(from: image, sourcePath: "", sourceDuration: 1, timestamp: 0, coreMLModel: cachedCoreMLModel,
                              useSFace: cachedCoreMLModelName == "SFace", chosenByUser: chosenByUser)
        }
        // 화질·각도 기준은 색인이 흐려지는 것을 막으려는 것입니다. 직접 고른 얼굴이 그 기준에만 걸리면 그대로 씁니다.
        var samples = faces(chosenByUser: false)
        if samples.isEmpty { samples = faces(chosenByUser: true) }
        guard !samples.isEmpty else {
            throw VideoLingoError.modelUnavailable("얼굴이 선명하게 보이지 않습니다. 얼굴이 크게 나온 정면 사진을 사용해 주세요.")
        }
        return samples.sorted { $0.faceCenterX < $1.faceCenterX }.map { Reference(sample: $0, backend: backend) }
    }

    func photoMatches(_ reference: Reference, people: [RecognizedPerson], threshold: Float) throws -> [UUID] {
        guard activeBackendName() == reference.backend else {
            throw VideoLingoError.modelUnavailable("얼굴 모델이 바뀌었습니다. 사진을 다시 선택해 주세요.")
        }
        var scores: [(id: UUID, distance: Float)] = []
        var compared = 0
        for person in people where person.recognitionKind != .voice {
            try Task.checkCancellation()
            let vector: [Float]
            if person.faceBackend == reference.backend && !person.centroidEmbedding.isEmpty {
                vector = person.centroidEmbedding
            } else {
                // Old archives and indexes created with another model need a common feature space.
                guard let jpeg = person.thumbnailJPEGData,
                      let faces = try? references(.clipboard(jpeg)), faces.count == 1,
                      let first = faces.first else { continue }
                vector = first.sample.embedding
            }
            guard vector.count == reference.sample.embedding.count, !vector.isEmpty else { continue }
            compared += 1
            let distance = PersonStoryEngine.cosineDistance(reference.sample.embedding, vector)
            if distance <= min(0.48, max(0.04, threshold)) { scores.append((person.id, distance)) }
        }
        guard compared > 0 else {
            throw VideoLingoError.modelUnavailable("현재 색인에 비교할 얼굴이 없습니다. 인물 탭에서 얼굴로 다시 색인해 주세요.")
        }
        return scores.sorted { $0.distance < $1.distance }.prefix(5).map(\.id)
    }
}
