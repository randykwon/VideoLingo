import AppKit
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

extension VideoEditorModel {
    /// 방송 프레임레이트: 지정값이 없으면 원본에 가장 가까운 표준값입니다.
    var broadcastFrameRate: BroadcastFrameRate {
        project.exportOptions.broadcast.resolvedFrameRate(sourceFPS: previewNominalFPS)
    }

    /// 방송 편집 마감: 프레임 정렬, J/L컷, 오디오 크로스페이드, 점프컷 확대를 한 번에 적용합니다.
    func applyBroadcastFinishing() {
        guard !project.clips.isEmpty else {
            broadcastStatus = "타임라인에 클립이 없습니다."
            return
        }
        let result = BroadcastFinishing.apply(to: project, rate: broadcastFrameRate)
        guard result.project.clips != project.clips else {
            broadcastStatus = "편집 마감: \(result.summary)"
            return
        }
        mutateProject(rebuildComposition: true) { $0.clips = result.project.clips }
        broadcastStatus = "편집 마감 적용: \(result.summary) (⌘Z로 되돌리기)"
        statusMessage = broadcastStatus
    }

    /// 보이는 자막 트랙을 방송 자막 규칙(줄 길이·두 줄·표시 시간·간격·안전 영역)에 맞춥니다.
    func conformCaptionsForBroadcast() {
        let rate = broadcastFrameRate
        var changed = 0
        var tracks = project.subtitleTracks
        for i in tracks.indices where tracks[i].isVisible && tracks[i].name != BroadcastLowerThirds.trackName {
            let result = BroadcastCaptionRules.conform(tracks[i], rate: rate)
            changed += result.changed
            tracks[i] = result.track
        }
        guard changed > 0 else {
            broadcastStatus = "자막이 이미 방송 규칙에 맞습니다."
            return
        }
        mutateProject { $0.subtitleTracks = tracks }
        broadcastStatus = "방송 자막 규칙 적용: \(changed)곳을 고쳤습니다 (⌘Z로 되돌리기)."
        statusMessage = broadcastStatus
    }

    /// 긴 자막을 뜻에 맞게 나눕니다. 편집용 모델이 끊을 자리를 정하고, 모델이 없으면 앱의 규칙으로 나눕니다.
    func phraseCaptions(appModel: AppModel) {
        guard captionPhrasingTask == nil else { return }
        guard !project.phrasingTracks.isEmpty else {
            broadcastStatus = "보이는 자막이 없습니다."
            return
        }
        broadcastStatus = "긴 자막을 찾는 중…"
        let snapshot = project, preference = aiEditPreference
        captionPhrasingTask = Task { [weak self] in
            var marks: [CaptionMarks] = [], note: String?
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                let made = try await EditAgentService.phrased(snapshot, client: client) { [weak self] in self?.broadcastStatus = "끊을 자리 찾는 중 · \($0)" }
                (marks, note) = (made.marks, made.note)
            } catch {
                note = "편집용 모델을 쓸 수 없어 앱의 규칙으로 나눴습니다."
            }
            guard let self else { return }
            self.captionPhrasingTask = nil
            guard !Task.isCancelled else { self.broadcastStatus = "자막 나누기를 취소했습니다. 바뀐 것은 없습니다."; return }
            guard self.project.id == snapshot.id, self.project.subtitleTracks == snapshot.subtitleTracks else {
                self.broadcastStatus = "그사이 자막이 바뀌어 나누지 않았습니다. 다시 눌러 주세요."
                return
            }
            var tracks = snapshot
            let changed = tracks.phraseSubtitles(marks: marks)
            guard changed > 0 else {
                self.broadcastStatus = "자막이 이미 화면에 맞게 나뉘어 있습니다."
                return
            }
            self.mutateProject { $0.subtitleTracks = tracks.subtitleTracks }
            self.broadcastStatus = (["자막 \(changed)줄을 뜻에 맞게 나눴습니다 (⌘Z로 되돌리기)."] + [note].compactMap { $0 }).joined(separator: " ")
            self.statusMessage = self.broadcastStatus
        }
    }

    /// 숫자·비교·장소를 말하는 대사에 맞는 그림을 찾아 `done`에 넘깁니다. 모델이 없으면 앱의 규칙으로 고릅니다.
    func findPictures(appModel: AppModel, done: @escaping @MainActor (_ picks: [PictureDirector.Pick], _ note: String?) -> Void) {
        guard pictureTask == nil else { return }
        let snapshot = project, preference = aiEditPreference
        pictureStatus = "대사를 읽는 중…"
        pictureTask = Task { [weak self] in
            var picks: [PictureDirector.Pick] = [], note: String?
            if !PictureDirector.asks(snapshot).isEmpty {
                do {
                    let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                    let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                    picks = try await EditAgentService.pictured(snapshot, client: client) { [weak self] in self?.pictureStatus = "맞는 그림 고르는 중 · \($0)" }
                } catch {
                    note = "편집용 모델을 쓸 수 없어 앱의 규칙으로 골랐습니다."
                }
            }
            guard let self else { return }
            self.pictureTask = nil
            guard !Task.isCancelled else { self.pictureStatus = "그림 찾기를 취소했습니다. 바뀐 것은 없습니다."; return }
            guard self.project == snapshot else { self.pictureStatus = "그사이 편집이 바뀌어 멈췄습니다. 다시 눌러 주세요."; return }
            self.pictureStatus = ""
            done(picks, note)
        }
    }

    /// 찾은 그림을 한 번에 넣습니다.
    func addPictures(_ items: [PictureProposal]) {
        let graphics = items.compactMap { if case .graphic(let g) = $0.content { g } else { nil } }
        let clips = items.compactMap { if case .bRoll(let clip) = $0.content { clip } else { nil } }
        guard !items.isEmpty else { return }
        mutateProject(rebuildComposition: !clips.isEmpty) {
            $0.graphicLayers += graphics
            $0.overlayClips += clips
        }
        selectedGraphicID = graphics.first?.id
    }

    func directPictures(appModel: AppModel) {
        findPictures(appModel: appModel) { [weak self] picks, note in
            guard let self else { return }
            let items = PictureDirector.plan(self.project, picks: picks)
            guard !items.isEmpty else {
                self.pictureStatus = "숫자나 비교, 장소를 말하는 자막이 없거나 이미 그림이 있습니다."
                return
            }
            self.addPictures(items)
            self.pictureStatus = (["그림 \(items.count)개를 넣었습니다 (⌘Z로 되돌리기)."] + [note].compactMap { $0 }).joined(separator: " ")
            self.statusMessage = self.pictureStatus
        }
    }

    /// 자막의 화자 이름으로 인물 하단 자막(로어서드) 트랙을 만들거나 바꿉니다.
    func generateLowerThirds() {
        guard let track = BroadcastLowerThirds.generate(from: project.subtitleTracks, rate: broadcastFrameRate) else {
            broadcastStatus = "자막에 화자 이름이 없어 인물 자막을 만들 수 없습니다. 자막의 화자 칸에 '이름 | 직함'을 넣어 주세요."
            return
        }
        mutateProject { proj in
            proj.subtitleTracks.removeAll { $0.name == BroadcastLowerThirds.trackName }
            proj.subtitleTracks.append(track)
        }
        broadcastStatus = "인물 하단 자막 \(track.cues.count)개를 만들었습니다."
        statusMessage = broadcastStatus
    }

    /// 편집·자막 QC를 바로 하고, 마지막 납품 파일이 있으면 파일 QC도 함께 합니다.
    func runBroadcastQC(includeFile: Bool) {
        guard !isRunningBroadcastQC else { return }
        let rate = broadcastFrameRate
        let options = project.exportOptions.broadcast
        let snapshot = project
        let file = includeFile ? lastExportedURL : nil
        isRunningBroadcastQC = true
        broadcastStatus = file == nil ? "편집·자막 QC 중…" : "납품 파일 QC 중 (\(file!.lastPathComponent))…"
        Task { [weak self] in
            var report: BroadcastQCReport
            do {
                if let file {
                    report = try await BroadcastMasterService.qc(file: file, project: snapshot, options: options, rate: rate)
                } else {
                    report = BroadcastQCReport(spec: options.spec, duration: snapshot.totalDuration,
                                               issues: BroadcastQC.reviewProject(snapshot, rate: rate))
                }
            } catch {
                report = BroadcastQCReport(spec: options.spec, issues: [BroadcastQCIssue(.error, .format, error.localizedDescription)])
            }
            guard let self else { return }
            self.isRunningBroadcastQC = false
            self.broadcastQCReport = report
            self.broadcastQCReportURL = nil
            self.showsBroadcastQC = true
            self.broadcastStatus = report.summary
        }
    }

    /// FCPXML·EDL로 편집 목록을 저장합니다(방송국 편집실에서 원본으로 이어 작업).
    func exportEditDecisionLists() {
        guard !project.clips.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "FCPXML·EDL 내보내기"
        let baseName = project.title.isEmpty ? "edit" : project.title
        panel.nameFieldStringValue = "\(baseName).fcpxml"
        panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        panel.message = "같은 이름의 .edl(CMX3600)과 .srt도 함께 저장합니다."
        if let dir = primarySourceURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = project.exportOptions.broadcast
        let rate = broadcastFrameRate
        let base = url.deletingPathExtension()
        do {
            try EditDecisionListExporter.fcpxml(project: project, rate: rate, width: options.width, height: options.height, startTimecode: options.startTimecode)
                .write(to: base.appendingPathExtension("fcpxml"), atomically: true, encoding: .utf8)
            try EditDecisionListExporter.cmx3600(project: project, rate: rate, startTimecode: options.startTimecode)
                .write(to: base.appendingPathExtension("edl"), atomically: true, encoding: .utf8)
            if project.subtitleTracks.contains(where: { $0.isVisible && !$0.cues.isEmpty }) {
                try ASSSubtitleExporter.srt(tracks: project.subtitleTracks)
                    .write(to: base.appendingPathExtension("srt"), atomically: true, encoding: .utf8)
            }
            broadcastStatus = "\(base.lastPathComponent).fcpxml · .edl 저장 (\(rate.title)fps\(rate.isDropFrame ? " DF" : ""))"
            statusMessage = broadcastStatus
        } catch {
            errorMessage = "편집 목록 저장 실패: \(error.localizedDescription)"
        }
    }

    /// 방송식 B-Roll 자동 배치: 미디어 빈의 B-Roll을 대사·점프컷·긴 화면에 맞춰 V2에 덮습니다.
    func placeBRollAutomatically(appModel: AppModel) {
        guard !isPlacingBRoll else { return }
        let candidates = project.mediaBin.filter { $0.role == .bRoll || $0.role == .graphic }
        guard !project.clips.isEmpty else {
            broadcastStatus = "타임라인에 클립이 없습니다."
            return
        }
        guard !candidates.isEmpty else {
            broadcastStatus = project.mediaBin.isEmpty
                ? "미디어 빈에 B-Roll 영상을 먼저 넣어 주세요 (빈 탭 → 추가)."
                : "미디어 빈에 B-Roll로 분류된 자료가 없습니다. 빈 탭에서 'AI 분석'을 누르거나 역할을 B-Roll로 바꿔 주세요."
            return
        }
        isPlacingBRoll = true
        broadcastStatus = "B-Roll 자리 찾는 중…"
        let rate = broadcastFrameRate
        let preference = aiEditPreference
        Task { [weak self] in
            guard let self else { return }
            // 1) 태그가 없는 자료는 Apple Vision으로 장면 태그를 붙입니다.
            var bin = self.project.mediaBin
            for i in bin.indices where (bin[i].role == .bRoll || bin[i].role == .graphic) && (bin[i].visualTags.isEmpty || bin[i].screenSamples == nil) {
                self.broadcastStatus = "B-Roll 장면 분석 중: \(bin[i].displayName)"
                let indexed = await MediaBinIndexerService.indexAssetWithVision(bin[i])
                if bin[i].visualTags.isEmpty { bin[i].visualTags = indexed.tags }
                bin[i].screenSamples = indexed.samples
            }
            // 1-2) 비전 LLM이 있으면 자료 화면을 한국어로 설명해 둡니다(대사와 직접 맞춰 볼 수 있게).
            if self.aiUseVisionLLM,
               let vision = FootageIndexService.visionClient(
                   for: try? await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel),
                   modelOverride: self.aiVisionModel) {
                for i in bin.indices where (bin[i].role == .bRoll || bin[i].role == .graphic) && bin[i].visualDescription == nil {
                    self.broadcastStatus = "\(vision.label)가 B-Roll 화면 보는 중: \(bin[i].displayName)"
                    guard let description = await FootageIndexService.describeAsset(bin[i], client: vision.client) else { break }
                    bin[i].visualDescription = description
                }
            }
            let assets = bin.filter { $0.role == .bRoll || $0.role == .graphic }
            // 2) 편집용 LLM이 있으면 대사와 자료를 짝짓습니다. 없으면 장면 태그로만 고릅니다.
            let cues = self.project.subtitleTracks
                .filter { $0.isVisible && $0.name != BroadcastLowerThirds.trackName }
                .flatMap(\.cues).sorted { $0.startTime < $1.startTime }
            var matches: [BRollPlanner.Match] = []
            var usedLLM = false
            if !cues.isEmpty, let llm = try? await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel) {
                self.broadcastStatus = "\(llm.displayLabel)로 대사와 B-Roll 짝짓는 중…"
                let prompt = BRollPlanner.llmPrompt(cues: Array(cues.prefix(160)), assets: assets)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 1)
                if let user = try? await llm.fittedPrompt(system: prompt.system, user: prompt.user),
                   let raw = try? await client.complete(instructions: prompt.system, prompt: user, maximumTokens: min(1500, llm.maxOutputTokens), schema: BRollPlanner.schema) {
                    matches = BRollPlanner.parseLLM(raw, cues: Array(cues.prefix(160)), assets: assets)
                    usedLLM = true
                }
            }
            var working = self.project
            working.mediaBin = bin
            let result = BRollPlanner.plan(project: working, assets: assets, rate: rate, matches: matches)
            self.isPlacingBRoll = false
            guard !result.placements.isEmpty else {
                self.broadcastStatus = result.summary + ". 자막이 있어야 대사에 맞출 수 있고, B-Roll이 2초보다 길어야 합니다."
                return
            }
            let applied = BRollPlanner.apply(result, to: working)
            self.mutateProject(rebuildComposition: true) { proj in
                proj.mediaBin = applied.mediaBin
                proj.overlayClips = applied.overlayClips
                proj.clips = applied.clips
            }
            var message = result.summary + (usedLLM ? " (LLM 매칭)" : " (장면 태그 매칭)")
            if result.skippedJumpCuts > 0 { message += " · 맞는 자료가 없어 확대로 둔 점프컷 \(result.skippedJumpCuts)" }
            self.broadcastStatus = message + " — ⌘Z로 되돌리기"
            self.statusMessage = self.broadcastStatus
        }
    }

    func saveBroadcastQCReport() {
        guard let report = broadcastQCReport else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.title.isEmpty ? "edit" : project.title).qc.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = project.exportOptions.broadcast
        try? report.text(title: lastExportedURL?.lastPathComponent ?? project.title, rate: broadcastFrameRate, startTimecode: options.startTimecode)
            .write(to: url, atomically: true, encoding: .utf8)
    }
}
