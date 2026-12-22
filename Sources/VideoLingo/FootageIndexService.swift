import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import SoundAnalysis
import Synchronization
import VideoLingoCore

/// 원본 영상을 샷 카드로 색인합니다. 화면 설명은 비전 LLM(이미지를 읽는 모델)에 맡기고,
/// 그런 모델이 없거나 실패하면 Apple Vision 분류·얼굴 수·밝기로 채웁니다.
enum FootageIndexService {
    static func isCurrent(_ project: VideoEditProject) async -> Bool {
        guard let index = project.footageIndex, index.covers(project),
              let versions = index.sourceVersions else { return false }
        return await Task.detached(priority: .utility) {
            Set(project.clips.map(\.sourcePath)).allSatisfy {
                versions[$0] == SceneCache.version(URL(fileURLWithPath: $0))
            }
        }.value
    }

    /// 색인에서 컷 사이의 최소 간격(초)입니다.
    static let cutGap = 0.4

    /// 원본 하나를 화면 전환 기준으로 나눈 샷입니다.
    static func shots(url: URL, duration: Double) async throws -> [ShotCard] {
        let full = VideoClipSegment(sourcePath: url.path, sourceDuration: duration)
        let cuts = try await SceneCutDetectionService.shared.detectCuts(
            placements: EditTimelineEngine.clipPlacements(in: [full]), sensitivity: .balanced, minCutGap: cutGap,
            thumbnails: false, onProgress: { _, _ in }).cuts.map(\.sourceTime)
        return FootageIndexer.visualCards(path: url.path, duration: duration, cuts: cuts, firstID: 1)
    }

    /// 비전 LLM에 한 번에 보내는 샷 수입니다(이미지 4장).
    static let batchSize = 4

    static func visionClient(for llm: ResolvedAIEditLLM?, modelOverride: String) -> (client: ExternalLLMClient, label: String)? {
        guard let llm else { return nil }
        let name = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        var config = llm.configuration
        if !name.isEmpty, let custom = ExternalLLMClient.Configuration(endpoint: llm.configuration.endpoint.absoluteString,
                                                                       model: name, apiKey: llm.configuration.apiKey) {
            config = custom
        }
        return (ExternalLLMClient(configuration: config, timeout: 240, maxAttempts: 1), name.isEmpty ? llm.displayLabel : name)
    }

    static func build(
        project: VideoEditProject,
        vision: (client: ExternalLLMClient, label: String)?,
        analyzeSounds: Bool = false,
        highlightsOnly: Bool = false,
        partial: (@MainActor @Sendable ([ShotCard]) -> Void)? = nil,
        status: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> FootageIndex {
        var seen = Set<String>()
        let sources = project.clips.filter { seen.insert($0.sourcePath).inserted }
        var cards: [ShotCard] = []
        var durations: [String:Double] = [:], versions: [String:String] = [:]
        var boundaries: [String:[Double]] = [:]
        var warnings: [String] = []
        // 워커를 쓰기로 했으면 워커가 먼저 계산해 저장해 둡니다. 아래 과정은 저장된 결과를 쓰고, 없는 것만 이 Mac에서 계산합니다.
        warnings += try await AnalysisWorkerCenter.prepareScenes(sources: sources, sounds: analyzeSounds, frames: !highlightsOnly, status: status)
        for (offset,source) in sources.enumerated() {
            try Task.checkCancellation()
            let path = source.sourcePath, duration = source.sourceDuration
            let url = source.sourceURL
            let label = "\(offset+1)/\(sources.count) · \(source.displayName)"
            guard FileManager.default.isReadableFile(atPath:path), duration.isFinite, duration > 0 else {
                warnings.append("\(source.displayName) · 원본 읽기 실패")
                continue
            }
            durations[path] = duration
            versions[path] = SceneCache.version(url)
            await status("화면 전환 분석 \(label)")
            let full = VideoClipSegment(sourcePath:path,sourceDuration:duration)
            do {
                let result = try await SceneCutDetectionService.shared.detectCuts(
                    placements:EditTimelineEngine.clipPlacements(in:[full]), sensitivity:.balanced, minCutGap:cutGap,
                    thumbnails:false, onProgress:{ _,_ in })
                boundaries[path] = result.cuts.map(\.sourceTime)
            } catch is CancellationError { throw CancellationError() }
            catch { warnings.append("\(source.displayName) · 전환 분석 실패, 시간 기준 분할") }
            await status("화질·무음 확인 \(label)")
            var events: [SceneEvidence] = []
            do { events = try await SceneCutDetectionService.shared.quality(url:url,duration:duration) }
            catch is CancellationError { throw CancellationError() }
            catch { warnings.append("\(source.displayName) · FFmpeg 품질 검사 생략") }
            if analyzeSounds {
                await status("소리 분류 \(label)")
                do { events += try await SoundEvents.analyze(url) }
                catch is CancellationError { throw CancellationError() }
                catch { warnings.append("\(source.displayName) · 소리 분류 불가") }
            }
            let visual = FootageIndexer.visualCards(path:path,duration:duration,cuts:boundaries[path] ?? [],firstID:cards.count+1)
            let sorted = events.sorted { $0.start < $1.start }
            var cursor = 0
            for var card in visual {
                while cursor < sorted.count && sorted[cursor].end <= card.start { cursor += 1 }
                card.evidence = sorted[cursor...].prefix { $0.start < card.end }.filter { $0.end > card.start }
                cards.append(card)
            }
        }
        guard !cards.isEmpty else { throw VideoLingoError.modelUnavailable("분석할 원본을 열 수 없습니다.") }
        cards = FootageIndexer.attachingDialogue(to:cards,project:project)
        // A transient highlight pass does not need per-frame OCR, contact sheets or face detection.
        // Do not install this reduced index as the project's full scene index.
        if highlightsOnly {
            try Task.checkCancellation()
            var index = FootageIndex(cards: cards, visionLabel: "장면 전환·품질 분석", sourceDurations: durations)
            index.sourceVersions = versions
            var checked = project
            checked.footageIndex = index
            guard await isCurrent(checked) else {
                throw VideoLingoError.modelUnavailable("원본을 읽을 수 없거나 분석 중 파일이 변경되었습니다.")
            }
            return index
        }
        var features: [(Int,VNFeaturePrintObservation)] = []
        var failedFrames = 0
        var visionLabel = "Apple Vision"
        var visionError: String?
        var useVision = vision != nil
        for batchStart in stride(from: 0, to: cards.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(cards[batchStart..<min(cards.count, batchStart + batchSize)])
            await status("샷 색인 \(min(cards.count, batchStart + batch.count))/\(cards.count) · 화면 글자 OCR 및 장면 분석 중…")
            var sheets: [Data] = []
            for (offset, card) in batch.enumerated() {
                try Task.checkCancellation()
                let i = batchStart + offset
                let key = recordKey(version: versions[card.sourcePath] ?? "", start: card.start, end: card.end)
                var record = SceneCache.read(VisualRecord.self,key:key)
                if record == nil {
                    record = try await visualRecord(for: card, url: URL(fileURLWithPath: card.sourcePath))
                    if let record { SceneCache.write(record, key: key) }
                }
                guard let record else {
                    failedFrames += 1
                    cards[i].quality = "unavailable"
                    sheets.append(Data())
                    continue
                }
                cards[i].visual = record.description
                cards[i].tags = record.tags
                cards[i].people = record.people
                cards[i].shot = record.shot
                cards[i].quality = record.quality
                cards[i].screenText = record.text
                cards[i].screenSamples = record.samples
                if let data = record.feature,
                   let observation = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self,from:data) {
                    var best: Float = 0.28
                    for (id,other) in features {
                        var distance: Float = 0
                        if (try? observation.computeDistance(&distance,to:other)) != nil, distance < best {
                            best = distance
                            cards[i].similarTo = id
                        }
                    }
                    features.append((card.id,observation))
                    if features.count > 32 { features.removeFirst() }
                }
                sheets.append(record.jpeg)
            }
            if let partial { await partial(Array(cards[batchStart..<(batchStart+batch.count)])) }
            guard useVision, let vision, sheets.allSatisfy({ !$0.isEmpty }) else { continue }
            await status("샷 색인 \(min(cards.count, batchStart + batch.count))/\(cards.count) · \(vision.label)가 화면 설명 중…")
            let prompt = FootageIndexer.visionPrompt(cards: Array(cards[batchStart..<(batchStart + batch.count)]))
            do {
                let raw = try await vision.client.completeWithImages(instructions: prompt.system, prompt: prompt.user,
                                                                     jpegImages: sheets, maximumTokens: 1400,
                                                                     schema: FootageIndexer.visionSchema)
                let described = FootageIndexer.parseVision(raw, count: batch.count)
                if described.isEmpty && batchStart == 0 {
                    throw VideoLingoError.modelUnavailable("화면 설명을 읽지 못했습니다")
                }
                for (n, shot) in described {
                    let i = batchStart + n - 1
                    cards[i].editCue = shot.cue
                    cards[i].visual = shot.visual
                    if !shot.shot.isEmpty { cards[i].shot = shot.shot }
                    cards[i].people = shot.people
                    cards[i].quality = shot.quality
                    cards[i].tags = shot.tags
                }
                visionLabel = vision.label + " (비전 LLM)"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 이미지를 못 읽는 모델이면 이후로는 Apple Vision만 씁니다.
                useVision = false
                visionError = error.localizedDescription
            }
        }
        if let visionError { warnings.append("비전 LLM 분석 중단 · " + String(visionError.prefix(120))) }
        if let visionError, !visionLabel.contains("비전 LLM") {
            visionLabel = "Apple Vision (비전 LLM 사용 못 함: \(visionError.prefix(80)))"
        }
        try Task.checkCancellation()
        for source in sources where versions[source.sourcePath] != nil {
            guard versions[source.sourcePath] == SceneCache.version(source.sourceURL) else {
                throw VideoLingoError.modelUnavailable("분석 중 원본이 변경되었습니다. 다시 분석하세요.")
            }
        }
        if failedFrames > 0 { warnings.append("프레임을 읽지 못한 장면 \(failedFrames)개") }
        var output = FootageIndex(cards:cards,visionLabel:visionLabel,sourceDurations:durations)
        output.sourceVersions = versions
        output.sceneBoundaries = boundaries
        output.analysisWarnings = warnings
        return output
    }

    /// B-Roll 자료 하나를 비전 LLM으로 설명합니다.
    static func describeAsset(_ asset: MediaBinAsset, client: ExternalLLMClient) async -> String? {
        let url = asset.sourceURL
        var frames: [CGImage] = []
        let times = asset.isImage ? [0.0] : [0.2, 0.5, 0.8].map { asset.inPoint + (asset.outPoint - asset.inPoint) * $0 }
        for time in times {
            if let frame = await VideoEditSignalAnalyzer.extractFrame(url: url, maxDimension: 384, at: time) { frames.append(frame) }
        }
        guard let sheet = contactSheet(frames) else { return nil }
        let card = ShotCard(id: 1, sourcePath: asset.sourcePath, start: 0, end: asset.duration)
        let prompt = FootageIndexer.visionPrompt(cards: [card])
        guard let raw = try? await client.completeWithImages(instructions: prompt.system, prompt: prompt.user, jpegImages: [sheet],
                                                             maximumTokens: 600, schema: FootageIndexer.visionSchema),
              let shot = FootageIndexer.parseVision(raw, count: 1)[1] else { return nil }
        return ([shot.visual] + shot.tags).joined(separator: " · ")
    }

    // MARK: 로컬 분석

    static func localDescription(_ image: CGImage) -> (visual: String, tags: [String], people: Int, shot: String, quality: String) {
        let classified = VideoEditSignalAnalyzer.shared.classifySceneFrame(image)
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([faces])
        let found = faces.results ?? []
        let largest = found.map { Double($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0
        let shot = found.isEmpty ? "" : MulticamFraming.classify(largestFaceArea: largest, faceCount: found.count).rawValue
        let luma = averageLuma(image)
        let quality = luma < 0.04 ? "black" : (luma < 0.12 ? "dark" : "ok")
        return (classified.description, Array(classified.tags.prefix(6)), found.count, shot, quality)
    }

    static func averageLuma(_ image: CGImage) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 0.5 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }

    /// 프레임들을 가로로 이어 붙인 JPEG(높이 216px)입니다.
    static func contactSheet(_ frames: [CGImage]) -> Data? {
        guard !frames.isEmpty else { return nil }
        let height = 216.0
        let widths = frames.map { Double($0.width) / Double(max(1, $0.height)) * height }
        let total = widths.reduce(0, +) + Double(frames.count - 1) * 4
        guard let context = CGContext(data: nil, width: Int(total), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: total, height: height))
        var x = 0.0
        for (frame, width) in zip(frames, widths) {
            context.draw(frame, in: CGRect(x: x, y: 0, width: width, height: height))
            x += width + 4
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}


extension FootageIndexService {
    static func thumbnail(for card: ShotCard) async -> CGImage? {
        let url = URL(fileURLWithPath: card.sourcePath)
        let key = recordKey(version: SceneCache.version(url), start: card.start, end: card.end)
        if let record = SceneCache.read(VisualRecord.self, key: key),
           let source = CGImageSourceCreateWithData(record.jpeg as CFData, nil),
           let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            let count = record.frameCount ?? FootageIndexer.sampleTimes(for: card).count
            guard count > 1 else { return sheet }
            let width = (sheet.width + 4) / count - 4
            return sheet.cropping(to: CGRect(x: (width + 4) * (count / 2), y: 0,
                                             width: width, height: sheet.height))
        }
        guard !Task.isCancelled else { return nil }
        return await VideoEditSignalAnalyzer.extractFrame(url: url, maxDimension: 160, at: (card.start + card.end) / 2)
    }

    static func recordKey(version: String, start: Double, end: Double) -> String { "local-v4/\(version)/\(start)/\(end)" }

    /// 샷 하나의 화면 글자·설명·얼굴 수·대표 화면입니다. 화면을 한 장도 못 읽으면 nil입니다.
    static func visualRecord(for card: ShotCard, url: URL) async throws -> VisualRecord? {
        var frames: [CGImage] = []
        var samples: [ScreenTextSample] = []
        for time in FootageIndexer.sampleTimes(for: card) {
            try Task.checkCancellation()
            if let frame = await VideoEditSignalAnalyzer.extractFrame(url: url, maxDimension: 960, at: time) {
                frames.append(frame)
                samples.append(contentsOf: recognizeText(frame, at: time))
            }
        }
        return frames.isEmpty ? nil : describe(frames, samples: samples)
    }

    struct VisualRecord: Codable, Sendable {
        var description: String
        var tags: [String]
        var people: Int
        var shot: String
        var quality: String
        var text: String
        var feature: Data?
        var jpeg: Data
        var frameCount: Int?
        var samples: [ScreenTextSample]
    }

    static func recognizeText(_ image: CGImage, at time: Double) -> [ScreenTextSample] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).prefix(32).compactMap { observation in
            guard let line = observation.topCandidates(1).first, line.confidence >= 0.5 else { return nil }
            let value = line.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let r = observation.boundingBox
            return ScreenTextSample(time: time, text: value, confidence: line.confidence,
                                    bounds: CGRect(x: r.minX, y: 1-r.maxY, width: r.width, height: r.height))
        }
    }

    private static func describe(_ frames: [CGImage], samples: [ScreenTextSample]) -> VisualRecord {
        let image = frames[frames.count/2]
        let local = localDescription(image)
        let printRequest = VNGenerateImageFeaturePrintRequest()
        try? VNImageRequestHandler(cgImage:image,options:[:]).perform([printRequest])
        let feature = printRequest.results?.first.flatMap { try? NSKeyedArchiver.archivedData(withRootObject:$0,requiringSecureCoding:true) }
        return VisualRecord(description:local.visual,tags:local.tags,people:local.people,shot:local.shot,
                            quality:local.quality,text:ScreenTextSample.summary(samples),
                            feature:feature,jpeg:contactSheet(frames) ?? Data(),frameCount:frames.count, samples:samples)
    }
}

final class SoundEvents: NSObject, SNResultsObserving, Sendable {
    let events = Mutex<[SceneEvidence]>([])
    let failure = Mutex(false)
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let names = ["speech":"대화","laughter":"웃음","belly_laugh":"웃음","applause":"박수","music":"음악","cheering":"환호"]
        guard let best = r.classifications.first, best.confidence >= 0.55, let name = names[best.identifier] else { return }
        let start = r.timeRange.start.seconds, end = r.timeRange.end.seconds
        guard start.isFinite && end.isFinite else { return }
        events.withLock { items in
            if let last = items.last, last.label == name && last.end+0.2 >= start {
                items[items.count-1].end = max(last.end,end)
                items[items.count-1].confidence = max(last.confidence,best.confidence)
            } else { items.append(.init(name,start:start,end:end,confidence:best.confidence)) }
        }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) { failure.withLock { $0 = true } }
    func requestDidComplete(_ request: SNRequest) {}

    static func key(_ url: URL) -> String { "sound-v1/" + SceneCache.version(url) }

    static func analyze(_ url: URL) async throws -> [SceneEvidence] {
        let key = Self.key(url)
        if let cache = SceneCache.read([SceneEvidence].self,key:key) { return cache }
        let asset = AVURLAsset(url:url)
        guard try await !asset.loadTracks(withMediaType:.audio).isEmpty else { return [] }
        let temp = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at:temp) }
        guard let export = AVAssetExportSession(asset:asset,presetName:AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try await export.export(to:temp,as:.m4a)
        let observer = SoundEvents()
        let analyzer = try SNAudioFileAnalyzer(url:temp)
        let request = try SNClassifySoundRequest(classifierIdentifier:.version1)
        try analyzer.add(request,withObserver:observer)
        try Task.checkCancellation()
        _ = await analyzer.analyze()
        try Task.checkCancellation()
        guard !observer.failure.withLock({ $0 }) else { throw CocoaError(.fileReadCorruptFile) }
        let result = observer.events.withLock { $0 }
        SceneCache.write(result,key:key)
        return result
    }
}


extension FootageIndexService {
    /// A few frames on demand when no current full index exists. Never upload raw frames.
    static func agentEvidence(project: VideoEditProject, query: String, time: Double, selection: Set<UUID>,
                              people: [RecognizedPerson], profile: VideoEditSignalProfile?, budget: Int,
                              sources: Set<EditEvidenceSource> = Set(EditEvidenceSource.allCases))
        async throws -> (project: VideoEditProject, block: String) {
        var snapshot = project
        let current = await isCurrent(project)
        if !current { snapshot.footageIndex = nil }
        let job = Task.detached(priority: .utility) { [snapshot] in
            var frames: [(Double,String)] = []
            var sampledText: [(Double,String)] = []
            let wantsVisual = sources.contains(.scenes) || sources.contains(.screen)
            let placements = EditTimelineEngine.clipPlacements(in: snapshot.clips)
            let total = snapshot.totalDuration
            if !current && wantsVisual && total > 0 {
                let requested = query.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)\s*초/).flatMap { Double($0.1) }
                var points = [requested ?? time]
                points += placements.filter { selection.contains($0.clip.id) }.prefix(2).map { ($0.timelineStart + $0.timelineEnd) / 2 }
                points += [0.15,0.5,0.85].map { total * $0 }
                var sampled: [Double] = []
                for raw in points {
                    try Task.checkCancellation()
                    let pos = min(max(0,total - 0.04), max(0,raw))
                    guard !sampled.contains(where: { abs($0-pos) < 0.4 }),
                          let part = placements.first(where: { $0.timelineStart <= pos && pos < $0.timelineEnd }) else { continue }
                    sampled.append(pos)
                    let source = part.clip.sceneSourceTime(offset: pos - part.timelineStart)
                    if let image = await VideoEditSignalAnalyzer.extractFrame(url: part.clip.sourceURL, maxDimension: 480, at: source) {
                        try Task.checkCancellation()
                        if sources.contains(.screen) {
                            for line in recognizeText(image, at: pos).prefix(6) { sampledText.append((pos, line.text)) }
                        }
                        guard sources.contains(.scenes) else {
                            if sampled.count == 4 { break }
                            continue
                        }
                        let info = localDescription(image)
                        var labels = info.visual.replacingOccurrences(of: "화자 1명", with: "얼굴 1명").components(separatedBy: " · ")
                        if info.people > 0 {
                            labels.append("얼굴 \(info.people)명")
                            if !info.shot.isEmpty { labels.append(info.shot) }
                        }
                        if info.quality == "dark" { labels.append("어두운 화면") }
                        if info.quality == "black" { labels.append("검은 화면") }
                        labels += info.tags.filter { $0.range(of: "[가-힣]", options: .regularExpression) != nil }
                        var seen = Set<String>()
                        frames.append((pos, labels.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " · ")))
                    }
                    if sampled.count == 4 { break }
                }
            }
            var sounds: [String: [SceneEvidence]] = [:]
            let labels = ["박수","웃음","환호","음악","대화"].filter { query.contains($0) }
            if sources.contains(.scenes) && !labels.isEmpty && (query.contains("장면") || query.contains("구간") || query.contains("소리") || query.contains("나오")) {
                let selected = placements.filter { selection.contains($0.clip.id) }
                let candidates = selected.isEmpty ? placements : selected
                for item in candidates {
                    try Task.checkCancellation()
                    let clip = item.clip
                    guard sounds[clip.sourcePath] == nil else { continue }
                    let detected = try? await SoundEvents.analyze(clip.sourceURL)
                    sounds[clip.sourcePath] = (detected ?? []).filter { labels.contains($0.label) }
                }
            }
            var signals = profile
            if let old = signals, let revision = try? URL(filePath: old.sourcePath).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               revision > old.analyzedAt { signals = nil }
            if sources.contains(.scenes), query.range(of: "무음|침묵|말없는|말 없는|공백", options: .regularExpression) != nil,
               let clip = (placements.first { selection.contains($0.clip.id) } ?? placements.first { $0.timelineStart <= time && time < $0.timelineEnd })?.clip {
                try Task.checkCancellation()
                if let audio = try? await VideoEditSignalAnalyzer.shared.analyze(url: clip.sourceURL, duration: clip.sourceDuration) {
                    if signals?.sourcePath == clip.sourcePath { signals?.silences = audio.silences } else { signals = audio }
                }
            }
            try Task.checkCancellation()
            return EditAgentGrounding.videoEvidence(project: snapshot, request: query, playhead: time, selected: selection,
                people: people, profile: signals, sounds: sounds, frames: frames, sources: sources, sampledText: sampledText, budget: budget)
        }
        let block = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        return (snapshot, block)
    }
}
