import AppKit
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

/// 얼굴 하나를 지정해 그 사람이 나오는 영상을 모두 찾습니다. 인물 스캔 결과는 바꾸지 않습니다.
@MainActor
@Observable
final class FaceFinderModel {
    private(set) var target: [PersonRecognitionService.Reference] = []
    private(set) var targetName = ""
    private(set) var targetImage: NSImage?
    /// 화면이나 사진에 여러 명이 있을 때 고를 얼굴.
    private(set) var choices: [PersonRecognitionService.Reference] = []
    private(set) var running = false
    private(set) var progress = 0.0
    private(set) var status = ""
    private(set) var error: String?
    /// 마지막으로 살펴본 영상 수. nil이면 아직 찾은 적이 없습니다.
    private(set) var searched: Int?
    private(set) var unreadable: [String] = []
    private(set) var videos: [FaceFinder.Video] = []
    var includeMediaBin = true
    /// 얼굴 모델마다 거리의 크기가 달라, 배율로 조절합니다(1 = 보통, 클수록 덜 닮은 얼굴도 포함).
    var tolerance = 1.0 { didSet { if tolerance != oldValue { match() } } }

    private struct Scan {
        var version: String
        var backend: String
        var step: TimeInterval
        var samples: [FaceSample]
    }
    /// 한 번 살펴본 영상은 다른 얼굴을 찾을 때 다시 읽지 않습니다.
    @ObservationIgnored private var scans: [String: Scan] = [:]
    @ObservationIgnored private var sources: [FaceFinder.Source] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var run = 0

    func reset() {
        cancel()
        scans = [:]
        clear()
    }

    func clear() {
        cancel()
        target = []
        targetName = ""
        targetImage = nil
        choices = []
        sources = []
        videos = []
        unreadable = []
        searched = nil
        status = ""
        error = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        run += 1
        if running { status = "얼굴 찾기를 중지했습니다." }
        running = false
    }

    /// 재생 위치의 화면에 보이는 얼굴을 찾습니다. 위에 겹친 영상(V2…)도 함께 봅니다.
    func pickFromPreview(_ editor: VideoEditorModel) {
        guard !editor.project.clips.isEmpty else { error = "먼저 타임라인에 영상을 추가해 주세요."; return }
        editor.pause()
        let time = editor.currentTime
        var shots: [(path: String, time: TimeInterval)] = []
        for clip in editor.activeOverlaysAtPlayhead where !clip.isImage && clip.videoHidden != true {
            shots.append((clip.sourcePath, clip.sourceStart + time - clip.timelineStart))
        }
        if let place = EditTimelineEngine.locate(timelineTime: time, in: editor.project.clips)?.placement {
            shots.append((place.clip.sourcePath, place.clip.sceneSourceTime(offset: time - place.timelineStart)))
        }
        start(editor, "화면에서 얼굴을 찾는 중…") { [shots] in
            var faces: [PersonRecognitionService.Reference] = []
            var read = false
            for shot in shots {
                guard let image = await PersonRecognitionService.frame(url: URL(filePath: shot.path), at: shot.time, exact: true) else { continue }
                read = true
                faces += (try? await PersonRecognitionService.shared.references(.frame(image))) ?? []
            }
            guard read else { throw VideoLingoError.modelUnavailable("이 위치의 화면을 읽지 못했습니다. 다른 위치에서 시도해 주세요.") }
            guard !faces.isEmpty else {
                throw VideoLingoError.modelUnavailable("이 화면에서 선명한 얼굴을 찾지 못했습니다. 얼굴이 정면으로 크게 보이는 위치에서 다시 눌러 주세요.")
            }
            return faces
        }
    }

    func pickPhoto(_ editor: VideoEditorModel) {
        let panel = NSOpenPanel()
        panel.message = "찾을 사람의 얼굴 사진을 고르세요. 얼굴은 이 Mac의 편집 영상과만 비교합니다."
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.prompt = "이 얼굴로 찾기"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pickPhoto(url, editor)
    }

    func pickPhoto(_ url: URL, _ editor: VideoEditorModel) {
        start(editor, "사진에서 얼굴을 찾는 중…") { try await PersonRecognitionService.shared.references(.file(url)) }
    }

    /// 인물 목록에서 고른 사람. 여러 각도의 얼굴을 함께 견줍니다.
    func pick(_ person: RecognizedPerson, _ editor: VideoEditorModel) {
        let samples = editor.lastFaceSamples
        begin("‘\(person.name)’의 얼굴을 준비하는 중…")
        let run = run
        task = Task {
            let refs = await PersonRecognitionService.shared.lookupReferences(person, samples: samples)
            guard run == self.run else { return }
            guard !refs.isEmpty else { return fail("‘\(person.name)’의 얼굴 사진이 선명하지 않습니다. 재생 화면에서 얼굴을 직접 지정해 주세요.") }
            await search(refs, name: person.name, image: editor.personThumbnails[person.id], editor, run)
        }
    }

    /// 인물 뱅크에 저장한 사람.
    func pick(_ refs: [PersonRecognitionService.Reference], name: String, image: NSImage?, _ editor: VideoEditorModel) {
        begin("")
        guard !refs.isEmpty else { return fail("지금 얼굴 모델로 견줄 수 있는 얼굴이 없습니다. 이 사람의 사진을 다시 추가해 주세요.") }
        let run = run
        task = Task { await search(refs, name: name, image: image, editor, run) }
    }

    func choose(_ face: PersonRecognitionService.Reference, _ editor: VideoEditorModel) {
        begin("")
        let run = run
        task = Task { await search([face], name: "지정한 얼굴", image: nil, editor, run) }
    }

    /// 같은 얼굴로 다시 찾습니다(영상을 더했거나 범위를 바꿨을 때).
    func searchAgain(_ editor: VideoEditorModel) {
        guard !target.isEmpty else { return }
        let refs = target, name = targetName, image = targetImage
        begin("")
        let run = run
        task = Task { await search(refs, name: name, image: image, editor, run) }
    }

    private func begin(_ text: String) {
        cancel()
        choices = []
        error = nil
        progress = 0
        status = text
        running = true
    }

    private func fail(_ message: String) {
        running = false
        status = ""
        error = message
    }

    private func start(_ editor: VideoEditorModel, _ text: String,
                       _ load: @escaping @Sendable () async throws -> [PersonRecognitionService.Reference]) {
        begin(text)
        let run = run
        task = Task {
            do {
                let faces = try await load()
                guard run == self.run else { return }
                if faces.count == 1 {
                    await search(faces, name: "지정한 얼굴", image: nil, editor, run)
                } else {
                    choices = faces
                    running = false
                    status = "얼굴 \(faces.count)개가 보입니다. 찾을 사람을 누르세요."
                }
            } catch VideoLingoError.modelUnavailable(let message) {
                if run == self.run { fail(message) }
            } catch {
                if run == self.run { fail(error.localizedDescription) }
            }
        }
    }

    private func search(_ refs: [PersonRecognitionService.Reference], name: String, image: NSImage?,
                        _ editor: VideoEditorModel, _ run: Int) async {
        target = refs
        targetName = name
        targetImage = image ?? refs.first?.sample.thumbnailJPEGData.flatMap(NSImage.init(data:))
        videos = []
        searched = nil
        unreadable = []
        let backend = await PersonRecognitionService.shared.activeBackendName()
        guard run == self.run else { return }
        guard refs.allSatisfy({ $0.backend == backend }) else {
            target = []
            return fail("얼굴 모델이 바뀌었습니다. 얼굴을 다시 지정해 주세요.")
        }
        let all = FaceFinder.sources(in: editor.project, includeMediaBin: includeMediaBin)
        sources = all
        guard !all.isEmpty else { return fail("살펴볼 영상이 없습니다. 먼저 영상을 추가해 주세요.") }
        let versions = Dictionary(uniqueKeysWithValues: all.map { ($0.path, SceneCache.version(URL(filePath: $0.path))) })
        let known = all.filter { $0.duration > 0.2 }
        let step = PersonIndex.step(total: known.reduce(0) { $0 + $1.duration }, maxFrames: 2400)
        let rest = all.filter { source in
            guard let old = scans[source.path] else { return true }
            return old.version != versions[source.path] || old.backend != backend || old.step > step + 0.001
        }
        do {
            if !rest.isEmpty {
                status = "영상 \(rest.count)개에서 얼굴을 살펴보는 중…"
                // 길이를 모르는 영상은 스캐너가 길이를 읽고 간격을 정합니다.
                let samples = try await AnalysisWorkerCenter.scanFaces(
                    sources: rest.map { .init(path: $0.path, duration: $0.duration, ranges: $0.duration > 0.2 ? [0...$0.duration] : nil) },
                    rangeStep: step
                ) { [weak self] value, text in
                    Task { @MainActor [weak self] in
                        guard let self, run == self.run, self.running else { return }
                        self.progress = value
                        self.status = text
                    }
                }
                try Task.checkCancellation()
                guard run == self.run else { return }
                let failed = await PersonRecognitionService.shared.unreadableSources
                guard run == self.run else { return }
                let found = Dictionary(grouping: samples, by: \.sourcePath)
                for source in rest {
                    if found[source.path] == nil, failed.contains(URL(filePath: source.path).lastPathComponent) {
                        scans[source.path] = nil
                        unreadable.append(source.name)
                    } else {
                        // 썸네일은 여기서 쓰지 않으니 메모리에 두지 않습니다.
                        let light = (found[source.path] ?? []).map { var s = $0; s.thumbnailJPEGData = nil; return s }
                        scans[source.path] = Scan(version: versions[source.path] ?? "", backend: backend, step: step, samples: light)
                    }
                }
            }
            running = false
            status = ""
            searched = all.count - unreadable.count
            match()
        } catch is CancellationError {
            if run == self.run { cancel() }
        } catch {
            if run == self.run { fail("얼굴 찾기 실패: \(error.localizedDescription)") }
        }
    }

    private func match() {
        guard searched != nil, let backend = target.first?.backend else { return }
        let threshold = Self.baseDistance(backend) * Float(tolerance)
        let refs = target.map(\.sample.embedding)
        videos = sources.enumerated().compactMap { i, source in
            guard let scan = scans[source.path], scan.backend == backend else { return nil }
            let segments = FaceFinder.segments(samples: scan.samples, references: refs, threshold: threshold, step: scan.step,
                                               duration: scan.samples.first?.sourceDuration ?? source.duration)
            return segments.isEmpty ? nil : .init(index: i + 1, source: source, segments: segments)
        }
    }

    /// CoreML 얼굴 모델은 다른 사람과의 거리가 크고, Vision 특징은 모두 가깝습니다.
    /// 0.52는 `Tests/FaceIndexScore`의 개선용 세트에서 점수가 고르게 높던 범위(0.49–0.60) 안의 값입니다.
    static func baseDistance(_ backend: String) -> Float { backend.hasPrefix("CoreML") ? 0.52 : 0.12 }

    /// 타임라인에 없는 구간을 V1 끝에 붙입니다.
    func append(_ segment: FaceFinder.Segment, of video: FaceFinder.Video, to editor: VideoEditorModel) {
        editor.appendBinAssetToV1(MediaBinAsset(
            sourcePath: video.source.path, displayName: video.source.name, duration: video.source.duration,
            inPoint: segment.start, outPoint: segment.end))
    }
}
