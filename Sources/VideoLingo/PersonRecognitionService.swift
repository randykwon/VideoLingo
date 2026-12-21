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
/// 3) 좌우 반전 TTA(Horizontal-Flip Test-Time Augmentation) + 선택적 CoreML ArcFace/MobileFaceNet 또는 정렬 Vision+랜드마크 기하 하이브리드 임베딩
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
        guard !sources.isEmpty else { return [] }

        let coreMLModel = loadCoreMLFaceModelIfAvailable()
        let backendTag = cachedCoreMLModelName.map { "CoreML · \($0)" } ?? "정렬 Vision+랜드마크"

        var allSamples: [FaceSample] = []
        let totalSources = sources.count
        unreadableSources = []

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
                    coreMLModel: coreMLModel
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
        coreMLModel: VNCoreMLModel?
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
            if abs(yawRad) > 0.80 { continue }

            let quality = matchedCaptureQuality(for: box, in: qualityObservations)
            if quality < 0.14 { continue }

            // 1) UI 아바타용 자연스러운 여백(22%) 썸네일 크롭
            let thumbCG = cropNaturalThumbnail(from: cgImage, box: box)
            let thumbData = thumbCG.flatMap { encodeThumbnailJPEG($0, maxDimension: 320) }

            // 2) 임베딩 전용: 눈 수평 정렬 + 배경 제거 내부 얼굴 칩 (Canonical Aligned Face Chip)
            let chipSize = coreMLModel != nil ? 112 : 160
            guard let alignedChip = alignAndCropCanonicalFace(from: cgImage, face: face, outputSize: chipSize) else {
                continue
            }

            // 3) Horizontal-Flip TTA (원본 + 좌우 반전 평균으로 좌우 조명/각도 편향 제거)
            let embedding: [Float]?
            if let coreMLModel {
                embedding = computeCoreMLFaceEmbeddingTTA(for: alignedChip, model: coreMLModel)
            } else {
                let visual = computeVisionFeaturePrintTTA(for: alignedChip)
                let geom = extractLandmarkGeometryDescriptor(from: face)
                if let visual {
                    embedding = combineVisualAndGeometry(visual: visual, geometry: geom)
                } else {
                    embedding = nil
                }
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

    // MARK: - 정렬 Vision FeaturePrint (TTA) + 랜드마크 기하 비율 하이브리드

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

    /// 조명·배경에 무관한 10차원 정규화 안면 기하 비율(눈 간격 기준 코·입·눈썹·턱 비율)을 추출합니다.
    private static func extractLandmarkGeometryDescriptor(from face: VNFaceObservation) -> [Float] {
        guard let lm = face.landmarks,
              let lEyePts = lm.leftEye?.normalizedPoints, !lEyePts.isEmpty,
              let rEyePts = lm.rightEye?.normalizedPoints, !rEyePts.isEmpty
        else { return [] }

        let lEye = averagePoint(lEyePts)
        let rEye = averagePoint(rEyePts)
        let iod = max(0.05, hypot(rEye.x - lEye.x, rEye.y - lEye.y))
        let eyeMid = CGPoint(x: (lEye.x + rEye.x) * 0.5, y: (lEye.y + rEye.y) * 0.5)

        let nosePts = lm.nose?.normalizedPoints ?? []
        let noseMid = nosePts.isEmpty ? CGPoint(x: 0.5, y: 0.45) : averagePoint(nosePts)
        let mouthPts = lm.outerLips?.normalizedPoints ?? []
        let mouthMid = mouthPts.isEmpty ? CGPoint(x: 0.5, y: 0.25) : averagePoint(mouthPts)

        let lBrowPts = lm.leftEyebrow?.normalizedPoints ?? []
        let rBrowPts = lm.rightEyebrow?.normalizedPoints ?? []
        let lBrowMid = lBrowPts.isEmpty ? CGPoint(x: lEye.x, y: lEye.y + 0.1) : averagePoint(lBrowPts)
        let rBrowMid = rBrowPts.isEmpty ? CGPoint(x: rEye.x, y: rEye.y + 0.1) : averagePoint(rBrowPts)

        let lEyeW = (lEyePts.map(\.x).max() ?? lEye.x) - (lEyePts.map(\.x).min() ?? lEye.x)
        let rEyeW = (rEyePts.map(\.x).max() ?? rEye.x) - (rEyePts.map(\.x).min() ?? rEye.x)
        let mouthW = (mouthPts.map(\.x).max() ?? mouthMid.x) - (mouthPts.map(\.x).min() ?? mouthMid.x)
        let noseW = (nosePts.map(\.x).max() ?? noseMid.x) - (nosePts.map(\.x).min() ?? noseMid.x)

        let contourPts = lm.faceContour?.normalizedPoints ?? []
        let jawW = (contourPts.map(\.x).max() ?? 1) - (contourPts.map(\.x).min() ?? 0)
        let chinY = contourPts.map(\.y).min() ?? 0

        let raw: [CGFloat] = [
            hypot(noseMid.x - eyeMid.x, noseMid.y - eyeMid.y) / iod,
            hypot(mouthMid.x - eyeMid.x, mouthMid.y - eyeMid.y) / iod,
            hypot(mouthMid.x - noseMid.x, mouthMid.y - noseMid.y) / iod,
            mouthW / iod,
            noseW / iod,
            ((lEyeW + rEyeW) * 0.5) / iod,
            ((lBrowMid.y - lEye.y) + (rBrowMid.y - rEye.y)) * 0.5 / iod,
            (mouthMid.y - chinY) / iod,
            jawW / iod,
            (eyeMid.y - chinY) / iod
        ]
        return PersonStoryEngine.l2Normalize(raw.map { Float($0) })
    }

    private static func combineVisualAndGeometry(visual: [Float], geometry: [Float]) -> [Float] {
        guard !geometry.isEmpty else { return visual }
        // 시각 임베딩 0.86 + 안면 기하 비율 0.14 (L2 정규화 후 결합)
        let vWeight: Float = 0.927 // sqrt(0.86)
        let gWeight: Float = 0.374 // sqrt(0.14)
        var combined: [Float] = []
        combined.reserveCapacity(visual.count + geometry.count)
        for v in visual { combined.append(v * vWeight) }
        for g in geometry { combined.append(g * gWeight) }
        return PersonStoryEngine.l2Normalize(combined)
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
