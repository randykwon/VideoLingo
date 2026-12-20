import AppKit
import Foundation
import VideoLingoCore

// MARK: - VideoEditorModel + VLM 인물 2차 검증 · 자연어 영상 검색

extension VideoEditorModel {
    private static let vlmSettingsDefaultsKey = "VideoLingo.vlmConnectionSettingsV1"

    static func loadPersistedVLMSettings() -> VLMConnectionSettings {
        guard let data = UserDefaults.standard.data(forKey: vlmSettingsDefaultsKey),
              let decoded = try? JSONDecoder().decode(VLMConnectionSettings.self, from: data)
        else { return VLMConnectionSettings() }
        return decoded
    }

    func saveVLMSettings() {
        if let data = try? JSONEncoder().encode(vlmSettings) {
            UserDefaults.standard.set(data, forKey: Self.vlmSettingsDefaultsKey)
        }
    }

    private func resolveVLMConfiguration(appModel: AppModel) async throws -> ExternalLLMClient.Configuration {
        if vlmSettings.useEditingLLM {
            let resolved = try await AIEditPlannerService.resolveLLM(preference: aiEditPreference, appModel: appModel)
            return resolved.configuration
        }
        guard let config = ExternalLLMClient.Configuration(
            endpoint: vlmSettings.endpoint,
            model: vlmSettings.modelName,
            apiKey: vlmSettings.apiKey.isEmpty ? nil : vlmSettings.apiKey
        ) else {
            throw VideoLingoError.modelUnavailable("VLM 서버 주소와 모델 이름을 올바르게 입력해 주세요. (예: http://127.0.0.1:11434 / qwen2.5vl:7b)")
        }
        return config
    }

    // MARK: - 2A) 경계선 인물 쌍 VLM 동일인 검증

    func runVLMFaceVerification(appModel: AppModel) {
        guard recognizedPeople.count >= 2 else {
            vlmVerificationError = "비교할 인물이 2명 이상 필요합니다. 먼저 인물 스캔을 실행해 주세요."
            return
        }
        saveVLMSettings()

        let candidates = VLMVideoSearchEngine.findBorderlinePersonPairs(
            people: recognizedPeople,
            minDistance: 0.10,
            maxDistance: 0.50,
            maxPairs: 10
        )
        guard !candidates.isEmpty else {
            vlmVerificationResults = []
            vlmVerificationStatus = "경계선 구간에 있는 애매한 인물 쌍이 없습니다."
            vlmVerificationError = nil
            return
        }

        var jpegByPersonID: [UUID: Data] = [:]
        for (pid, image) in personThumbnails {
            if let jpeg = VLMVideoSearchService.jpegData(from: image, maxDimension: 384, quality: 0.82) {
                jpegByPersonID[pid] = jpeg
            }
        }

        jobRuns[.faces] = nil
        vlmVerificationTask?.cancel()
        isRunningVLMVerification = true
        vlmVerificationProgress = 0.05
        vlmVerificationStatus = "VLM 연결 중…"
        vlmVerificationError = nil

        let runID = UUID()
        jobRuns[.faces] = runID
        let input = project
        vlmVerificationTask = Task(priority: .utility) { [weak self] in
            guard let self, self.jobRuns[.faces] == runID else { return }
            defer {
                if self.jobRuns[.faces] == runID {
                    self.jobRuns[.faces] = nil
                    self.isRunningVLMVerification = false
                    self.vlmVerificationTask = nil
                }
            }
            do {
                let config = try await self.resolveVLMConfiguration(appModel: appModel)
                let results = try await VLMVideoSearchService.verifyBorderlinePeople(
                    candidates: candidates,
                    personThumbnailsJPEG: jpegByPersonID,
                    configuration: config,
                    onProgress: { [weak self] frac, text in
                        Task { @MainActor in
                            guard self?.jobRuns[.faces] == runID else { return }
                            self?.vlmVerificationProgress = frac
                            self?.vlmVerificationStatus = text
                        }
                    }
                )
                try Task.checkCancellation()
                guard input.id == self.project.id, Self.sameTiming(input.clips, self.project.clips) else {
                    throw VideoLingoError.modelUnavailable("분석 중 영상 구간이 바뀌었습니다. 다시 실행하세요.")
                }
                self.vlmVerificationResults = results
                let sameCount = results.filter(\.isSamePerson).count
                self.vlmVerificationStatus = "VLM 검증 완료 · \(results.count)쌍 중 \(sameCount)쌍 동일인 추정"
                self.isRunningVLMVerification = false
            } catch is CancellationError {
                guard self.jobRuns[.faces] == runID else { return }
                self.isRunningVLMVerification = false
                self.vlmVerificationStatus = "VLM 검증이 취소되었습니다."
            } catch {
                guard self.jobRuns[.faces] == runID else { return }
                self.isRunningVLMVerification = false
                self.vlmVerificationError = error.localizedDescription
            }
        }
    }

    func cancelVLMVerification() {
        jobRuns[.faces] = nil
        vlmVerificationTask?.cancel()
        vlmVerificationTask = nil
        isRunningVLMVerification = false
    }

    /// VLM이 동일인으로 판정한 단일 쌍을 병합합니다 (이전으로 복원 스택에 기록됨).
    func applyVLMVerificationMerge(resultID: String) {
        guard let idx = vlmVerificationResults.firstIndex(where: { $0.id == resultID }) else { return }
        let res = vlmVerificationResults[idx]
        guard !res.isApplied else { return }
        let ids = Set([res.candidate.personAID, res.candidate.personBID])
        let existing = recognizedPeople.filter { ids.contains($0.id) }
        guard existing.count == 2 else {
            vlmVerificationResults[idx].isApplied = true
            return
        }
        mergePerson(sourceID: res.candidate.personBID, into: res.candidate.personAID)
        vlmVerificationResults[idx].isApplied = true
        vlmVerificationStatus = "'\(res.candidate.personAName)' ← '\(res.candidate.personBName)' 병합 완료 (이전으로 복원 가능)"
    }

    /// VLM이 동일인으로 판정한(신뢰도 >= minConfidence) 모든 쌍을 일괄 병합합니다.
    func applyAllVerifiedVLMMerges(minConfidence: Double = 0.65) {
        var applied = 0
        for idx in vlmVerificationResults.indices {
            let res = vlmVerificationResults[idx]
            guard res.isSamePerson, res.confidence >= minConfidence, !res.isApplied else { continue }
            let hasA = recognizedPeople.contains(where: { $0.id == res.candidate.personAID })
            let hasB = recognizedPeople.contains(where: { $0.id == res.candidate.personBID })
            if hasA && hasB {
                mergePerson(sourceID: res.candidate.personBID, into: res.candidate.personAID)
                applied += 1
            }
            vlmVerificationResults[idx].isApplied = true
        }
        if applied > 0 {
            vlmVerificationStatus = "VLM 검증 동일인 \(applied)쌍을 일괄 병합했습니다."
        }
    }

    // MARK: - 2B) 자연어 영상 장면 · 인물 검색

    func runVLMVideoSearch(appModel: AppModel) {
        let query = vlmSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            vlmSearchError = "찾고 싶은 장면이나 인물 특징을 입력해 주세요."
            return
        }
        saveVLMSettings()

        var sources: [VLMVideoSearchService.SearchSource] = []
        var seen = Set<String>()
        for clip in project.clips where seen.insert(clip.sourcePath).inserted {
            sources.append(VLMVideoSearchService.SearchSource(path: clip.sourcePath, duration: clip.sourceDuration))
        }
        guard !sources.isEmpty else {
            vlmSearchError = "검색할 영상이 편집 타임라인에 없습니다."
            return
        }

        jobRuns[.search] = nil
        vlmSearchTask?.cancel()
        isRunningVLMSearch = true
        vlmSearchProgress = 0.04
        vlmSearchStatus = "VLM 연결 중…"
        vlmSearchError = nil

        let frameCount = max(8, min(60, vlmSearchFrameCount))

        let runID = UUID()
        jobRuns[.search] = runID
        let input = project
        vlmSearchTask = Task(priority: .utility) { [weak self] in
            guard let self, self.jobRuns[.search] == runID else { return }
            defer {
                if self.jobRuns[.search] == runID {
                    self.jobRuns[.search] = nil
                    self.isRunningVLMSearch = false
                    self.vlmSearchTask = nil
                }
            }
            do {
                let config = try await self.resolveVLMConfiguration(appModel: appModel)
                let output = try await VLMVideoSearchService.searchVideo(
                    sources: sources,
                    query: query,
                    maxFramesPerSource: frameCount,
                    batchSize: 4,
                    configuration: config,
                    onProgress: { [weak self] frac, text in
                        Task { @MainActor in
                            guard self?.jobRuns[.search] == runID else { return }
                            self?.vlmSearchProgress = frac
                            self?.vlmSearchStatus = text
                        }
                    }
                )
                var decodedImages: [UUID: NSImage] = [:]
                for (id, data) in output.thumbnailsJPEG {
                    if let img = NSImage(data: data) {
                        decodedImages[id] = img
                    }
                }
                try Task.checkCancellation()
                guard input.id == self.project.id, Self.sameTiming(input.clips, self.project.clips) else {
                    throw VideoLingoError.modelUnavailable("분석 중 영상 구간이 바뀌었습니다. 다시 실행하세요.")
                }
                self.vlmSearchMatches = output.matches
                self.vlmSearchThumbnails = decodedImages
                self.vlmSearchStatus = output.matches.isEmpty
                    ? "조건에 맞는 장면을 찾지 못했습니다. 검색어를 조금 넓혀 보세요."
                    : "총 \(output.matches.count)개의 일치 장면을 찾았습니다."
                self.isRunningVLMSearch = false
            } catch is CancellationError {
                guard self.jobRuns[.search] == runID else { return }
                self.isRunningVLMSearch = false
                self.vlmSearchStatus = "영상 검색이 취소되었습니다."
            } catch {
                guard self.jobRuns[.search] == runID else { return }
                self.isRunningVLMSearch = false
                self.vlmSearchError = error.localizedDescription
            }
        }
    }

    func cancelVLMSearch() {
        jobRuns[.search] = nil
        vlmSearchTask?.cancel()
        vlmSearchTask = nil
        isRunningVLMSearch = false
    }

    /// 검색된 장면을 현재 인물 스토리보드에 바로 추가합니다.
    func addVLMSearchMatchToStoryboard(_ match: VLMVideoSearchMatch) {
        var draft = personStoryDraft ?? PersonStoryDraft(
            title: "🔍 VLM 검색 스토리",
            template: .aiNarrative,
            summary: "자연어 영상 검색으로 모은 장면"
        )
        let beat = PersonStoryBeat(
            personID: UUID(),
            personName: "검색 장면",
            colorHex: "#0EA5E9",
            sourcePath: match.sourcePath,
            sourceDuration: match.sourceDuration,
            startTime: match.startTime,
            endTime: match.endTime,
            title: match.description,
            note: match.matchedReason.isEmpty ? vlmSearchQuery : match.matchedReason,
            transition: draft.beats.isEmpty ? .none : personStoryTransition,
            faceFocusX: 0.5
        )
        draft.beats.append(beat)
        let total = draft.beats.reduce(0) { $0 + $1.duration }
        draft.summary = "\(draft.beats.count)개 장면 · 약 \(Int(total.rounded()))초"
        personStoryDraft = draft
        statusMessage = "검색 장면을 스토리보드에 추가했습니다."
    }

    /// 검색된 장면을 타임라인 끝에 새 클립으로 바로 추가합니다.
    func appendVLMSearchMatchToTimeline(_ match: VLMVideoSearchMatch) {
        pushUndoSnapshotBeforeDrag()
        let clip = VideoClipSegment(
            sourcePath: match.sourcePath,
            sourceDuration: match.sourceDuration,
            sourceStart: match.startTime,
            sourceEnd: match.endTime,
            transitionIn: VideoClipTransition(type: project.clips.isEmpty ? .none : personStoryTransition, duration: 0.5)
        )
        project.clips.append(clip)
        selectedClipID = clip.id
        importSubtitlesForClips([clip])
        rebuildPreviewComposition(resumeAt: currentTime, autoPlay: false)
        statusMessage = "검색 장면(\(StorySourceTimeRangeSpec.formatTimecode(match.startTime))~\(StorySourceTimeRangeSpec.formatTimecode(match.endTime)))을 타임라인에 추가했습니다."
    }
}
