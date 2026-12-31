import AppKit
import AVFoundation
import Foundation
import VideoLingoCore

// MARK: - 인물 얼굴 인식 & 스토리 편집 워크플로우 (VideoEditorModel)

extension VideoEditorModel {
    /// 현재 타임라인(또는 미디어 빈 포함)의 영상에서 얼굴을 인식해 인물별로 분류합니다.
    /// `timelineOnly`이면 원본 전체 대신 타임라인(V1·V2…)에 쓰인 구간만 촘촘히 살핍니다(편집 도우미의 인물 색인).
    func scanPeopleInProject(includeMediaBin: Bool = false, timelineOnly: Bool = false, faceOnly: Bool = false) {
        guard !isScanningPeople else { return }
        guard !isLoadingPersonScans else {
            personScanError = "저장된 인물 기록을 불러오는 중입니다. 잠시 뒤 다시 시도해 주세요."
            return
        }
        personAutoFill.cancel(reset: true)

        var seenPaths = Set<String>()
        var sources: [PersonRecognitionService.ScanSource] = []

        var step = 0.8
        if timelineOnly {
            let used = PersonIndex.usedRanges(in: project)
            step = PersonIndex.step(total: used.flatMap(\.ranges).reduce(0) { $0 + $1.upperBound - $1.lowerBound })
            for item in used where seenPaths.insert(item.path).inserted {
                sources.append(.init(path: item.path, duration: item.duration, ranges: item.ranges))
            }
        } else {
            for clip in project.clips {
                if seenPaths.insert(clip.sourcePath).inserted {
                    sources.append(.init(path: clip.sourcePath, duration: clip.sourceDuration))
                }
            }
        }
        if includeMediaBin {
            for asset in project.mediaBin where !asset.isImage {
                if seenPaths.insert(asset.sourcePath).inserted {
                    sources.append(.init(path: asset.sourcePath, duration: asset.duration))
                }
            }
        }

        guard !sources.isEmpty else {
            personScanError = "분석할 영상이 타임라인에 없습니다. 먼저 영상을 불러오세요."
            return
        }

        // 다시 스캔하면 목록이 새로 만들어집니다. 저장하지 않은 이름·병합은 버전 기록에 남기고, 붙인 이름은 이어 갑니다.
        let named = recognizedPeople
        if !named.isEmpty, activePersonScanVersion?.people != named { savePersonScanVersion(isAutoSaved: true) }
        let rangeStep = step
        let mergeGap = max(2.5, step * 1.4)

        personScanTask?.cancel()
        // 중지 직후 다시 시작하면 늦게 끝난 이전 스캔이 새 스캔의 상태를 건드리지 않게 합니다.
        personScanRun += 1
        let run = personScanRun
        isScanningPeople = true
        personScanProgress = 0.02
        let mode: PersonRecognitionMode = faceOnly ? .face : personRecognitionMode
        personScanStatus = switch mode {
        case .face: "Apple Vision 얼굴 스캔 준비 중…"
        case .voice: "목소리 음색(화자) 분석 준비 중…"
        case .faceAndVoice: "얼굴 + 목소리 통합 분석 준비 중…"
        }
        personScanError = nil

        let sensitivity = Float(faceClusterSensitivity)
        let padSeconds = faceCapturePadSeconds
        let minDuration = faceCaptureMinDuration
        let transcripts = buildSourceTranscriptMap()
        let voiceSources = sources.map { VoiceRecognitionService.ScanSource(path: $0.path, duration: $0.duration) }

        personScanTask = Task { [weak self] in
            do {
                let backend = mode == .voice ? nil : await PersonRecognitionService.shared.activeBackendName()
                var faceSamples: [FaceSample] = []
                var voiceSamples: [VoiceSample] = []

                switch mode {
                case .face:
                    faceSamples = try await AnalysisWorkerCenter.scanFaces(
                        sources: sources,
                        rangeStep: rangeStep,
                        onProgress: { [weak self] progress, message in
                            Task { @MainActor [weak self] in
                                guard let self, self.personScanRun == run else { return }
                                self.personScanProgress = progress
                                self.personScanStatus = message
                            }
                        }
                    )
                case .voice:
                    voiceSamples = try await VoiceRecognitionService.shared.scanVoices(
                        sources: voiceSources,
                        transcriptsBySource: transcripts,
                        onProgress: { [weak self] progress, message in
                            Task { @MainActor [weak self] in
                                guard let self, self.personScanRun == run else { return }
                                self.personScanProgress = progress
                                self.personScanStatus = message
                            }
                        }
                    )
                case .faceAndVoice:
                    faceSamples = try await AnalysisWorkerCenter.scanFaces(
                        sources: sources,
                        rangeStep: rangeStep,
                        onProgress: { [weak self] progress, message in
                            Task { @MainActor [weak self] in
                                guard let self, self.personScanRun == run else { return }
                                self.personScanProgress = progress * 0.65
                                self.personScanStatus = "[1/2 얼굴] \(message)"
                            }
                        }
                    )
                    voiceSamples = try await VoiceRecognitionService.shared.scanVoices(
                        sources: voiceSources,
                        transcriptsBySource: transcripts,
                        onProgress: { [weak self] progress, message in
                            Task { @MainActor [weak self] in
                                guard let self, self.personScanRun == run else { return }
                                self.personScanProgress = 0.65 + progress * 0.35
                                self.personScanStatus = "[2/2 목소리] \(message)"
                            }
                        }
                    )
                }

                guard let self, self.personScanRun == run else { return }
                try Task.checkCancellation()
                self.lastFaceSamples = faceSamples
                self.lastVoiceSamples = voiceSamples

                self.personScanStatus = "사람별로 묶는 중…"
                let boundaryMode = self.faceCaptureBoundaryMode
                let faces = faceSamples, voices = voiceSamples
                let result = await Task.detached(priority: .userInitiated) {
                    Self.cluster(
                        faceSamples: faces, voiceSamples: voices, mode: mode, sensitivity: sensitivity,
                        minDuration: minDuration, padSeconds: padSeconds, boundaryMode: boundaryMode,
                        transcripts: transcripts, mergeGap: mergeGap
                    )
                }.value
                // 스캔 중에 다른 프로젝트를 열었으면 그 기록을 다 읽은 뒤에 결과를 더합니다.
                await self.waitForPersonScans()
                // 묶는 동안 중지했거나 새 스캔이 시작됐으면 버립니다.
                guard self.personScanRun == run else { return }
                try Task.checkCancellation()
                if let faces = result.faces { self.lastFacePeople = faces }
                if let voices = result.voices { self.lastVoicePeople = voices }
                if let mappings = result.mappings { self.faceVoiceMappings = mappings }
                var clustered = PersonIndex.keepingNames(from: named, in: result.people, maxDistance: sensitivity)
                for i in clustered.indices where clustered[i].recognitionKind != .voice {
                    clustered[i].faceBackend = backend
                }
                // 인물 뱅크에 있는 사람이면 이름을 붙이고, 처음 보는 얼굴은 뱅크에 저장합니다.
                if backend != nil {
                    clustered = await FaceBankManager.shared.identify(clustered)
                    guard self.personScanRun == run else { return }
                    try Task.checkCancellation()
                    clustered = await FaceBankManager.shared.autoSave(clustered, samples: faces)
                    guard self.personScanRun == run else { return }
                    try Task.checkCancellation()
                }
                self.applyRecognizedPeople(clustered, preserveSelection: false)
                self.completedPersonScans += 1
                if !clustered.isEmpty { Task { await ScreenTextReader.shared.warmUp() } }
                self.isScanningPeople = false
                if clustered.isEmpty {
                    self.personScanStatus = mode == .voice ? "감지된 발화(목소리) 구간이 없습니다." : "감지된 인물이 없습니다."
                } else {
                    self.personScanStatus = "\(clustered.count)명의 인물을 구분했습니다 (\(mode.title))."
                    self.savePersonScanVersion(isAutoSaved: true, scannedMode: mode)
                    if !faceOnly { self.buildLocalPersonStoryDraft() }
                }
            } catch is CancellationError {
                guard let self, self.personScanRun == run else { return }
                self.isScanningPeople = false
                self.personScanStatus = "인물 스캔을 취소했습니다."
            } catch {
                guard let self, self.personScanRun == run else { return }
                self.isScanningPeople = false
                self.personScanError = "인물 분석 실패: \(error.localizedDescription)"
            }
        }
    }

    private struct PersonClusters: Sendable {
        var people: [RecognizedPerson] = []
        var faces: [RecognizedPerson]?
        var voices: [RecognizedPerson]?
        var mappings: [PersonStoryEngine.FaceVoiceMappingCandidate]?
    }

    /// 표본을 사람별로 묶습니다. 긴 영상은 오래 걸릴 수 있어 화면을 그리는 스레드 밖에서 부릅니다.
    private nonisolated static func cluster(
        faceSamples: [FaceSample],
        voiceSamples: [VoiceSample],
        mode: PersonRecognitionMode,
        sensitivity: Float,
        minDuration: TimeInterval,
        padSeconds: TimeInterval,
        boundaryMode: PersonCaptureBoundaryMode,
        transcripts: [String: [EditableSubtitleCue]],
        mergeGap: TimeInterval
    ) -> PersonClusters {
        var out = PersonClusters()
        if mode != .voice {
            out.faces = PersonStoryEngine.clusterFaces(
                faceSamples,
                distanceThreshold: sensitivity,
                mergeGapSeconds: mergeGap,
                minAppearanceDuration: minDuration,
                padSeconds: padSeconds,
                boundaryMode: boundaryMode,
                transcriptsBySource: transcripts
            )
        }
        if mode != .face {
            out.voices = PersonStoryEngine.clusterVoices(
                voiceSamples,
                distanceThreshold: sensitivity,
                minAppearanceDuration: minDuration,
                padSeconds: padSeconds,
                boundaryMode: boundaryMode,
                transcriptsBySource: transcripts
            )
        }
        if let faces = out.faces, let voices = out.voices {
            let mappings = PersonStoryEngine.estimateFaceVoiceMappings(facePeople: faces, voicePeople: voices)
            out.mappings = mappings
            out.people = PersonStoryEngine.applyFaceVoiceMappings(mappings, facePeople: faces, voicePeople: voices)
        } else {
            out.people = out.faces ?? out.voices ?? []
        }
        return out
    }

    func cancelPersonScan() {
        personScanTask?.cancel()
        personScanTask = nil
        personScanRun += 1
        isScanningPeople = false
        personScanStatus = "인물 스캔이 취소되었습니다."
    }

    /// 캐시된 얼굴/목소리 샘플을 현재 민감도·캡쳐 길이 설정으로 백그라운드에서 비동기 재분류합니다 (메인 스레드 버벅거림 방지).
    func reclusterDetectedFaces() {
        guard !lastFaceSamples.isEmpty || !lastVoiceSamples.isEmpty else { return }
        personReclusterTask?.cancel()
        isReclusteringPeople = true

        let mode = personRecognitionMode
        let sensitivity = Float(faceClusterSensitivity)
        let minDuration = faceCaptureMinDuration
        let padSeconds = faceCapturePadSeconds
        let boundaryMode = faceCaptureBoundaryMode
        let faceSamples = lastFaceSamples
        let voiceSamples = lastVoiceSamples
        let backend = recognizedPeople.compactMap(\.faceBackend).first
        let transcripts = buildSourceTranscriptMap()

        personReclusterTask = Task { [weak self] in
            // 연속 클릭/토글 시 불필요한 중복 연산을 막기 위한 짧은 디바운스
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled else { return }

            let computed = await Task.detached(priority: .userInitiated) { () -> (
                    people: [RecognizedPerson],
                    faces: [RecognizedPerson],
                    voices: [RecognizedPerson],
                    mappings: [PersonStoryEngine.FaceVoiceMappingCandidate]
                ) in
                switch mode {
                case .face:
                    let faces = PersonStoryEngine.clusterFaces(
                        faceSamples,
                        distanceThreshold: sensitivity,
                        minAppearanceDuration: minDuration,
                        padSeconds: padSeconds,
                        boundaryMode: boundaryMode,
                        transcriptsBySource: transcripts
                    )
                    return (faces, faces, [], [])
                case .voice:
                    let voices = PersonStoryEngine.clusterVoices(
                        voiceSamples,
                        distanceThreshold: sensitivity,
                        minAppearanceDuration: minDuration,
                        padSeconds: padSeconds,
                        boundaryMode: boundaryMode,
                        transcriptsBySource: transcripts
                    )
                    return (voices, [], voices, [])
                case .faceAndVoice:
                    let faces = PersonStoryEngine.clusterFaces(
                        faceSamples,
                        distanceThreshold: sensitivity,
                        minAppearanceDuration: minDuration,
                        padSeconds: padSeconds,
                        boundaryMode: boundaryMode,
                        transcriptsBySource: transcripts
                    )
                    let voices = PersonStoryEngine.clusterVoices(
                        voiceSamples,
                        distanceThreshold: sensitivity,
                        minAppearanceDuration: minDuration,
                        padSeconds: padSeconds,
                        boundaryMode: boundaryMode,
                        transcriptsBySource: transcripts
                    )
                    let mappings = PersonStoryEngine.estimateFaceVoiceMappings(facePeople: faces, voicePeople: voices)
                    let combined = PersonStoryEngine.applyFaceVoiceMappings(mappings, facePeople: faces, voicePeople: voices)
                    return (combined, faces, voices, mappings)
                }
            }.value

            guard !Task.isCancelled, let self else { return }
            if !computed.faces.isEmpty { self.lastFacePeople = computed.faces }
            if !computed.voices.isEmpty { self.lastVoicePeople = computed.voices }
            if mode == .faceAndVoice { self.faceVoiceMappings = computed.mappings }
            var people = PersonIndex.keepingNames(from: self.recognizedPeople, in: computed.people, maxDistance: sensitivity)
            for i in people.indices where people[i].recognitionKind != .voice { people[i].faceBackend = backend }
            if backend != nil {
                people = await FaceBankManager.shared.identify(people)
                guard !Task.isCancelled else { return }
            }
            self.applyRecognizedPeople(people, preserveSelection: false)
            self.isReclusteringPeople = false

            let modeDesc = boundaryMode == .dialogueSentence
                ? "대사 끝 기준"
                : "앞뒤 ±\(String(format: "%.1f", padSeconds))초 / 최소 \(String(format: "%.1f", minDuration))초"
            self.personScanStatus = "\(computed.people.count)명 · \(modeDesc)"
            if self.personStoryDraft != nil {
                self.buildLocalPersonStoryDraft()
            }
        }
    }

    private func applyRecognizedPeople(_ people: [RecognizedPerson], preserveSelection: Bool) {
        personAutoFill.cancel(reset: true)
        recognizedPeople = people
        var thumbs: [UUID: NSImage] = [:]
        for person in people {
            if let data = person.thumbnailJPEGData, let img = NSImage(data: data) {
                thumbs[person.id] = img
            }
        }
        personThumbnails = thumbs
        if preserveSelection {
            let validIDs = Set(people.map(\.id))
            selectedPersonIDs = selectedPersonIDs.intersection(validIDs)
        } else {
            selectedPersonIDs = Set(people.prefix(2).map(\.id))
        }
    }

    private func buildSourceTranscriptMap() -> [String: [EditableSubtitleCue]] {
        guard let activeTrack = project.subtitleTracks.first(where: { $0.isVisible && !$0.cues.isEmpty })
            ?? project.subtitleTracks.first(where: { !$0.cues.isEmpty })
        else { return [:] }

        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        var map: [String: [EditableSubtitleCue]] = [:]

        for placement in placements {
            for cue in activeTrack.cues {
                guard cue.endTime > placement.timelineStart && cue.startTime < placement.timelineEnd else { continue }
                let srcStart = placement.clip.sourceStart + max(0, cue.startTime - placement.timelineStart) * placement.clip.playbackRate
                let srcEnd = placement.clip.sourceStart + min(placement.timelineEnd - placement.timelineStart, cue.endTime - placement.timelineStart) * placement.clip.playbackRate
                map[placement.clip.sourcePath, default: []].append(EditableSubtitleCue(
                    startTime: srcStart,
                    endTime: srcEnd,
                    text: cue.text,
                    speaker: cue.speaker
                ))
            }
        }
        return map
    }

    // MARK: - 인물 관리 (이름 변경 · 병합 · 선택 · 삭제)

    func togglePersonSelection(_ personID: UUID) {
        if selectedPersonIDs.contains(personID) {
            selectedPersonIDs.remove(personID)
        } else {
            selectedPersonIDs.insert(personID)
        }
    }

    func renamePerson(_ personID: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = recognizedPeople.firstIndex(where: { $0.id == personID })
        else { return }
        recognizedPeople[idx].name = trimmed
        if let bankID = recognizedPeople[idx].bankID {
            Task { [weak self] in
                // 뱅크에 다른 이름으로 저장된 사람이면 잘못 알아본 것이므로 연결만 끊습니다.
                guard await !FaceBankManager.shared.learnName(trimmed, for: bankID), let self,
                      let i = self.recognizedPeople.firstIndex(where: { $0.id == personID && $0.name == trimmed }) else { return }
                self.recognizedPeople[i].bankID = nil
            }
        }
        // 이미 생성된 스토리보드 비트의 인물 이름도 함께 갱신합니다.
        if var draft = personStoryDraft {
            for i in draft.beats.indices where draft.beats[i].personID == personID {
                draft.beats[i].personName = trimmed
            }
            personStoryDraft = draft
        }
    }

    /// 인물 뱅크에서 바꾼 이름을 지금 인물 목록에도 옮깁니다.
    func applyBankName(_ name: String, was old: String, bankID: UUID) {
        guard !name.isEmpty else { return }
        for person in recognizedPeople where person.bankID == bankID && person.name != name
            && (PersonIndex.isAutomaticName(person.name) || person.name == old) {
            renamePerson(person.id, to: name)
        }
    }

    /// 지금 인물 목록의 얼굴을 인물 뱅크에 저장합니다. `ids`가 없으면 모두 저장합니다.
    func savePeopleToFaceBank(_ ids: Set<UUID>? = nil) {
        let people = recognizedPeople.filter { ids?.contains($0.id) ?? true }
        let samples = lastFaceSamples
        Task { [weak self] in
            let links = await FaceBankManager.shared.save(people, samples: samples)
            guard let self else { return }
            for i in self.recognizedPeople.indices {
                if let link = links[self.recognizedPeople[i].id] { self.recognizedPeople[i].bankID = link }
            }
        }
    }

    /// 이름과 정보를 붙이고 스캔 기록에 바로 저장해, 앱을 다시 켜도 남게 합니다.
    func setPersonProfile(_ personID: UUID, name: String, profile: PersonProfile?) {
        guard let idx = recognizedPeople.firstIndex(where: { $0.id == personID }) else { return }
        renamePerson(personID, to: name)
        recognizedPeople[idx].profile = profile?.isEmpty == false ? profile : nil
        let person = recognizedPeople[idx]
        var archive = PersonScanVersionArchive(
            nextVersionNumber: personScanNextVersionNumber,
            activeVersionID: activePersonScanVersionID,
            versions: personScanVersions
        )
        if let version = activePersonScanVersion?.id,
           archive.setProfile(versionID: version, personID: personID, name: person.name, profile: person.profile) {
            personScanVersions = archive.versions
            persistPersonScanVersions(archive)
        } else {
            savePersonScanVersion(isAutoSaved: true)
        }
        statusMessage = "\(person.name) 정보를 저장했습니다."
    }

    var canUndoPersonEdit: Bool { !personEditUndoStack.isEmpty }
    var canRedoPersonEdit: Bool { !personEditRedoStack.isEmpty }
    var lastPersonEditUndoLabel: String? { personEditUndoStack.last?.actionLabel }

    func pushPersonEditUndoSnapshot(actionLabel: String) {
        let snap = PersonEditUndoSnapshot(
            people: recognizedPeople,
            selectedIDs: selectedPersonIDs,
            actionLabel: actionLabel
        )
        personEditUndoStack.append(snap)
        if personEditUndoStack.count > 30 {
            personEditUndoStack.removeFirst(personEditUndoStack.count - 30)
        }
        personEditRedoStack.removeAll()
    }

    /// 자동 합치기 · 선택 합치기 · 분리 직전의 인물 상태로 복원합니다.
    func undoPersonEdit() {
        guard let previous = personEditUndoStack.popLast() else { return }
        let current = PersonEditUndoSnapshot(
            people: recognizedPeople,
            selectedIDs: selectedPersonIDs,
            actionLabel: previous.actionLabel
        )
        personEditRedoStack.append(current)
        applyRecognizedPeople(previous.people, preserveSelection: false)
        let valid = Set(previous.people.map(\.id))
        selectedPersonIDs = previous.selectedIDs.intersection(valid)
        if previous.actionLabel == PersonAutoFill.action { savePersonScanVersion(isAutoSaved: true) }
        personScanStatus = "'\(previous.actionLabel)' 이전으로 복원했습니다 (총 \(previous.people.count)명)."
        statusMessage = "인물 '\(previous.actionLabel)' 이전 상태로 복원"
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 복원한 인물 합치기 · 분리 작업을 다시 적용합니다.
    func redoPersonEdit() {
        guard let next = personEditRedoStack.popLast() else { return }
        let current = PersonEditUndoSnapshot(
            people: recognizedPeople,
            selectedIDs: selectedPersonIDs,
            actionLabel: next.actionLabel
        )
        personEditUndoStack.append(current)
        applyRecognizedPeople(next.people, preserveSelection: false)
        let valid = Set(next.people.map(\.id))
        selectedPersonIDs = next.selectedIDs.intersection(valid)
        if next.actionLabel == PersonAutoFill.action { savePersonScanVersion(isAutoSaved: true) }
        personScanStatus = "'\(next.actionLabel)' 다시 적용했습니다 (총 \(next.people.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    func mergePerson(sourceID: UUID, into targetID: UUID) {
        let merged = PersonStoryEngine.mergePeople(sourceID: sourceID, into: targetID, in: recognizedPeople)
        guard merged.count != recognizedPeople.count else { return }
        pushPersonEditUndoSnapshot(actionLabel: "개별 합치기")
        applyRecognizedPeople(merged, preserveSelection: true)
        selectedPersonIDs.insert(targetID)
        personScanStatus = "두 인물을 하나로 병합했습니다 (\(merged.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 화자 맞추기에서 같은 사람으로 확인한 인물들을 합칩니다. 인물 탭의 되돌리기 한 번으로 돌아갑니다.
    func joinPeople(_ joins: [FaceMerge.Join]) {
        let merged = FaceMerge.apply(joins, to: recognizedPeople)
        pushPersonEditUndoSnapshot(actionLabel: String(localized: "화자와 맞추기"))
        guard merged.count != recognizedPeople.count else { return }
        applyRecognizedPeople(merged, preserveSelection: true)
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 체크박스로 선택한 2명 이상의 동일인물을 하나로 일괄 병합합니다.
    func mergeSelectedPeople() {
        let ids = selectedPersonIDs
        guard ids.count >= 2 else { return }
        let before = recognizedPeople.count
        let result = PersonStoryEngine.mergeMultiplePeople(ids: ids, in: recognizedPeople)
        guard result.people.count < before else { return }
        pushPersonEditUndoSnapshot(actionLabel: "선택 합치기")
        applyRecognizedPeople(result.people, preserveSelection: false)
        if let targetID = result.targetID {
            selectedPersonIDs = [targetID]
        }
        let mergedAway = max(0, before - result.people.count)
        personScanStatus = "선택한 \(mergedAway + 1)명을 하나로 합쳤습니다 (총 \(result.people.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 임베딩 유사도가 높은 동일인물 클러스터들을 자동으로 합칩니다.
    func autoMergeSimilarPeople() {
        guard recognizedPeople.count >= 2 else { return }
        let threshold = Float(min(0.48, max(0.28, faceClusterSensitivity + 0.10)))
        let result = PersonStoryEngine.autoMergeSimilarPeople(recognizedPeople, maxDistance: threshold)
        if result.mergedCount == 0 {
            personScanStatus = "자동으로 합칠 유사 인물이 없습니다. 동일인물을 직접 체크해 '선택 합치기'를 사용하세요."
            return
        }
        pushPersonEditUndoSnapshot(actionLabel: "자동 합치기")
        applyRecognizedPeople(result.people, preserveSelection: true)
        personScanStatus = "동일인물 \(result.mergedCount)건을 자동으로 합쳤습니다 (총 \(result.people.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 한 인물에 다른 얼굴이 섞인 경우 임베딩 K=2 자동 분리(또는 구간 절반 분리)를 수행합니다.
    func splitPersonAuto(_ personID: UUID) {
        let before = recognizedPeople.count
        let transcripts = buildSourceTranscriptMap()
        let updated = PersonStoryEngine.autoSplitPerson(
            personID: personID,
            in: recognizedPeople,
            allSamples: lastFaceSamples,
            minAppearanceDuration: faceCaptureMinDuration,
            padSeconds: faceCapturePadSeconds,
            transcriptsBySource: transcripts
        )
        guard updated.count > before else {
            personScanStatus = "분리할 수 있는 추가 얼굴 샘플이나 출연 구간이 부족합니다."
            return
        }
        pushPersonEditUndoSnapshot(actionLabel: "2명 분리")
        applyRecognizedPeople(updated, preserveSelection: true)
        personScanStatus = "인물을 2명으로 자동 분리했습니다 (총 \(updated.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 특정 인물의 개별 출연 구간 1개를 별도 인물로 수동 분리합니다.
    func splitAppearance(_ segmentID: UUID, from personID: UUID) {
        let before = recognizedPeople.count
        let updated = PersonStoryEngine.splitAppearanceIntoNewPerson(
            personID: personID,
            segmentID: segmentID,
            in: recognizedPeople
        )
        guard updated.count > before else { return }
        pushPersonEditUndoSnapshot(actionLabel: "구간 분리")
        applyRecognizedPeople(updated, preserveSelection: true)
        personScanStatus = "선택한 출연 구간을 별도 인물로 분리했습니다 (총 \(updated.count)명)."
        if personStoryDraft != nil { buildLocalPersonStoryDraft() }
    }

    /// 현재 인식된 인물들의 공동 출연·교차 대화 기반 관계도를 계산합니다.
    var personRelationshipGraph: PersonStoryEngine.PersonRelationshipGraph {
        PersonStoryEngine.buildRelationshipGraph(from: recognizedPeople)
    }

    /// 관계도에서 선택한 두 인물로 교차 대화 스토리보드를 즉시 생성합니다.
    func buildDialogueStoryForRelationship(_ edge: PersonStoryEngine.PersonRelationshipEdge) {
        selectedPersonIDs = [edge.personAID, edge.personBID]
        personStoryTemplate = .dialogue
        buildLocalPersonStoryDraft()
        personScanStatus = "\(edge.personAName) ↔ \(edge.personBName) 교차 대화 스토리를 구성했습니다."
    }

    // MARK: - 얼굴 ↔ 목소리 동일인 매핑 검토 · 수동 지정 · 적용

    /// 현재 캐시된 얼굴·목소리(부족하면 자동 통합 스캔)를 바탕으로 얼굴↔목소리 동일인 매핑을 추정합니다.
    func refreshFaceVoiceMappings(includeMediaBin: Bool = false) {
        if lastFaceSamples.isEmpty || lastVoiceSamples.isEmpty {
            personRecognitionMode = .faceAndVoice
            scanPeopleInProject(includeMediaBin: includeMediaBin)
            return
        }
        let transcripts = buildSourceTranscriptMap()
        let faces = lastFacePeople.isEmpty
            ? PersonStoryEngine.clusterFaces(
                lastFaceSamples,
                distanceThreshold: Float(faceClusterSensitivity),
                minAppearanceDuration: faceCaptureMinDuration,
                padSeconds: faceCapturePadSeconds,
                transcriptsBySource: transcripts
            )
            : lastFacePeople
        let voices = lastVoicePeople.isEmpty
            ? PersonStoryEngine.clusterVoices(
                lastVoiceSamples,
                distanceThreshold: Float(faceClusterSensitivity),
                minAppearanceDuration: faceCaptureMinDuration,
                padSeconds: faceCapturePadSeconds,
                transcriptsBySource: transcripts
            )
            : lastVoicePeople
        lastFacePeople = faces
        lastVoicePeople = voices
        faceVoiceMappings = PersonStoryEngine.estimateFaceVoiceMappings(facePeople: faces, voicePeople: voices)
    }

    func updateFaceVoiceMapping(voiceID: UUID, assignedFaceID: UUID?) {
        guard let idx = faceVoiceMappings.firstIndex(where: { $0.voicePersonID == voiceID }) else { return }
        faceVoiceMappings[idx].facePersonID = assignedFaceID
        faceVoiceMappings[idx].facePersonName = lastFacePeople.first(where: { $0.id == assignedFaceID })?.name
        faceVoiceMappings[idx].isApproved = (assignedFaceID != nil)
    }

    func toggleFaceVoiceMappingApproval(voiceID: UUID) {
        guard let idx = faceVoiceMappings.firstIndex(where: { $0.voicePersonID == voiceID }) else { return }
        faceVoiceMappings[idx].isApproved.toggle()
    }

    func applyCurrentFaceVoiceMappings() {
        guard !lastFacePeople.isEmpty || !lastVoicePeople.isEmpty else { return }
        let applied = PersonStoryEngine.applyFaceVoiceMappings(
            faceVoiceMappings,
            facePeople: lastFacePeople,
            voicePeople: lastVoicePeople
        )
        let matchedCount = faceVoiceMappings.filter { $0.isApproved && $0.facePersonID != nil }.count
        applyRecognizedPeople(applied, preserveSelection: false)
        personScanStatus = "얼굴↔목소리 매핑 \(matchedCount)건 적용 완료 (총 \(applied.count)명)."
        if personStoryDraft != nil {
            buildLocalPersonStoryDraft()
        }
    }

    func deletePerson(_ personID: UUID) {
        recognizedPeople.removeAll { $0.id == personID }
        selectedPersonIDs.remove(personID)
        personThumbnails.removeValue(forKey: personID)
    }

    // MARK: - 스토리보드 생성 (로컬 템플릿 / AI LLM)

    func buildLocalPersonStoryDraft() {
        personStoryError = nil
        personStoryDraft = PersonStoryEngine.buildStoryDraft(
            from: recognizedPeople,
            selectedPersonIDs: selectedPersonIDs,
            template: personStoryTemplate,
            targetDuration: personStoryTargetDuration,
            transition: personStoryTransition,
            sourceRange: aiStoryOptions.sourceRange
        )
    }

    func generatePersonStory(appModel: AppModel) {
        guard !recognizedPeople.isEmpty else {
            personStoryError = "먼저 인물 얼굴 스캔을 실행해 주세요."
            return
        }
        if personStoryTemplate != .aiNarrative {
            buildLocalPersonStoryDraft()
            return
        }

        personStoryTask?.cancel()
        isGeneratingPersonStory = true
        personStoryError = nil

        let peopleSnapshot = recognizedPeople
        let selectionSnapshot = selectedPersonIDs
        let targetDuration = personStoryTargetDuration
        let instruction = personStoryPrompt
        var directingOptions = aiStoryOptions
        // 랜덤 구간 모드면 매 실행마다 실제 시간 구간을 하나 해석해 프롬프트·파서·폴백이 동일 기준을 쓰도록 고정
        if directingOptions.sourceRange.mode == .mixedRandom {
            directingOptions.sourceRange = PersonStoryEngine.resolveEffectiveSourceRange(
                for: directingOptions.sourceRange,
                people: peopleSnapshot,
                randomizeWhenUnconstrained: true
            )
        }
        let transition = personStoryTransition
        let preference = aiEditPreference

        let fallback = PersonStoryEngine.buildStoryDraft(
            from: peopleSnapshot,
            selectedPersonIDs: selectionSnapshot,
            template: .spotlight,
            targetDuration: targetDuration,
            transition: transition,
            sourceRange: directingOptions.sourceRange
        )

        personStoryTask = Task { [weak self] in
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                let prompt = PersonStoryEngine.buildAIStoryPrompt(
                    people: peopleSnapshot,
                    selectedPersonIDs: selectionSnapshot,
                    userInstruction: instruction,
                    targetDuration: targetDuration,
                    options: directingOptions
                )
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                let raw = try await client.complete(
                    instructions: "당신은 영상 스토리 편집 전문가입니다. 반드시 요청된 JSON 객체만 반환하세요.",
                    prompt: prompt,
                    maximumTokens: 1600
                )
                guard let self else { return }
                self.personStoryDraft = PersonStoryEngine.parseAIStoryResponse(
                    raw,
                    people: peopleSnapshot,
                    selectedPersonIDs: selectionSnapshot,
                    fallbackDraft: fallback,
                    sourceRange: directingOptions.sourceRange
                )
                self.isGeneratingPersonStory = false
            } catch is CancellationError {
                guard let self else { return }
                self.isGeneratingPersonStory = false
            } catch {
                guard let self else { return }
                self.personStoryDraft = fallback
                self.isGeneratingPersonStory = false
                self.personStoryError = "AI 스토리 생성 실패(기본 스토리로 대체): \(error.localizedDescription)"
            }
        }
    }

    /// 매번 새로운 컨셉·편집 기법·전환 팔레트·출연진 조합으로 랜덤 AI 스토리를 생성합니다.
    /// 편집용 LLM이 연결되어 있으면 AI가 기승전결을 편성하고, 미연결 시에도 선택된 편집 기법으로 로컬 스토리보드를 즉시 제공합니다.
    func generateRandomAIStory(
        appModel: AppModel,
        preferredTechnique: PersonStoryEngine.RandomEditingTechnique? = nil
    ) {
        guard !recognizedPeople.isEmpty else {
            personStoryError = "먼저 인물 스캔을 실행해 주세요."
            return
        }

        let userPreferredRange = aiStoryOptions.sourceRange
        let rawRecipe = PersonStoryEngine.pickRandomStoryRecipe(
            from: recognizedPeople,
            excludingConceptID: lastRandomStoryConceptID,
            preferredTechnique: preferredTechnique,
            preferredSourceRange: userPreferredRange,
            history: randomStoryHistory
        )
        // 사용자가 목표 길이를 지정해 둔 경우 그대로 유지합니다.
        let effectiveDuration = personStoryTargetDuration > 0 ? personStoryTargetDuration : rawRecipe.targetDuration
        let recipe = PersonStoryEngine.RandomStoryRecipe(
            concept: rawRecipe.concept,
            selectedPersonIDs: rawRecipe.selectedPersonIDs,
            targetDuration: effectiveDuration,
            transition: rawRecipe.transition,
            prompt: rawRecipe.prompt,
            technique: rawRecipe.technique,
            transitionPalette: rawRecipe.transitionPalette,
            directingOptions: rawRecipe.directingOptions,
            creativeSeed: rawRecipe.creativeSeed
        )
        lastRandomStoryConceptID = recipe.concept.id
        selectedPersonIDs = recipe.selectedPersonIDs
        personStoryTemplate = .aiNarrative
        personStoryTransition = recipe.transition
        personStoryPrompt = recipe.prompt
        // 사용자가 UI에서 고른 범위 설정은 유지하면서 나머지 연출 옵션만 반영
        var syncedOptions = recipe.directingOptions
        syncedOptions.sourceRange = userPreferredRange
        aiStoryOptions = syncedOptions

        let randomFallback = PersonStoryEngine.buildRandomLocalStoryDraft(
            recipe: recipe,
            people: recognizedPeople,
            avoidSegmentKeys: randomStoryHistory.recentSegmentKeys
        )

        personStoryTask?.cancel()
        isGeneratingPersonStory = true
        personStoryError = nil

        let peopleSnapshot = recognizedPeople
        let preference = aiEditPreference

        personStoryTask = Task { [weak self] in
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                let paletteNames = recipe.transitionPalette.transitions.map(\.rawValue).joined(separator: ", ")
                let instruction = """
                \(recipe.prompt)
                - 적용 편집 기법: \(recipe.technique.title) (\(recipe.technique.shortDescription))
                - 권장 전환 팔레트(\(recipe.transitionPalette.title)): [\(paletteNames)] 중 장면 분위기에 맞게 다양하게 믹스
                - 창의성 시드 #\(recipe.creativeSeed): 이전과 중복되지 않는 참신한 장면 순서와 인상적인 제목을 만들어줘.
                """
                let prompt = PersonStoryEngine.buildAIStoryPrompt(
                    people: peopleSnapshot,
                    selectedPersonIDs: recipe.selectedPersonIDs,
                    userInstruction: instruction,
                    targetDuration: recipe.targetDuration,
                    options: recipe.directingOptions
                )
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                let raw = try await client.complete(
                    instructions: "당신은 창의적인 영상 스토리 편집자입니다. 반드시 요청된 JSON 객체만 반환하세요.",
                    prompt: prompt,
                    maximumTokens: 1600
                )
                guard let self else { return }
                var parsed = PersonStoryEngine.parseAIStoryResponse(
                    raw,
                    people: peopleSnapshot,
                    selectedPersonIDs: recipe.selectedPersonIDs,
                    fallbackDraft: randomFallback,
                    sourceRange: recipe.directingOptions.sourceRange
                )
                if !parsed.title.hasPrefix("🎲") {
                    parsed.title = "🎲 \(parsed.title)"
                }
                // 전환이 전부 동일하면 팔레트 믹스로 시각적 다양성 보강
                let uniqueTransitions = Set(parsed.beats.dropFirst().map(\.transition))
                if parsed.beats.count >= 3 && uniqueTransitions.count <= 1 {
                    let hasHook = recipe.directingOptions.includeOpeningHook
                    for idx in parsed.beats.indices {
                        parsed.beats[idx].transition = recipe.transitionPalette.transition(
                            at: idx,
                            isAfterHook: hasHook,
                            seed: recipe.creativeSeed
                        )
                    }
                }
                self.randomStoryHistory.record(recipe: recipe, usedBeats: parsed.beats)
                self.personStoryDraft = parsed
                self.isGeneratingPersonStory = false
                self.personScanStatus = "랜덤 AI 스토리 생성 완료: \(recipe.concept.title) · \(recipe.technique.title)"
            } catch is CancellationError {
                guard let self else { return }
                self.isGeneratingPersonStory = false
            } catch {
                guard let self else { return }
                self.randomStoryHistory.record(recipe: recipe, usedBeats: randomFallback.beats)
                self.personStoryDraft = randomFallback
                self.isGeneratingPersonStory = false
                self.personScanStatus = "랜덤 스토리 생성 완료: \(recipe.concept.title) · \(recipe.technique.title) (로컬 자동 편성)"
            }
        }
    }

    /// 서로 다른 편집 기법·컨셉·전환 팔레트로 여러 버전의 랜덤 스토리를 한 번에 생성해 보관함에 저장하고 첫 번째 버전을 미리보기에 띄웁니다.
    func generateRandomAIStoryVariants(count: Int = 3) {
        guard !recognizedPeople.isEmpty else {
            personStoryError = "먼저 인물 스캔을 실행해 주세요."
            return
        }
        let userPreferredRange = aiStoryOptions.sourceRange
        let targetCount = max(2, min(5, count))
        let recipes = PersonStoryEngine.pickDiverseRandomRecipes(
            from: recognizedPeople,
            count: targetCount,
            preferredSourceRange: userPreferredRange,
            baseHistory: randomStoryHistory
        )
        guard !recipes.isEmpty else { return }

        var firstDraft: PersonStoryDraft?
        var firstRecipe: PersonStoryEngine.RandomStoryRecipe?
        var savedCount = 0

        for rawRecipe in recipes {
            let effectiveDuration = personStoryTargetDuration > 0 ? personStoryTargetDuration : rawRecipe.targetDuration
            let recipe = PersonStoryEngine.RandomStoryRecipe(
                concept: rawRecipe.concept,
                selectedPersonIDs: rawRecipe.selectedPersonIDs,
                targetDuration: effectiveDuration,
                transition: rawRecipe.transition,
                prompt: rawRecipe.prompt,
                technique: rawRecipe.technique,
                transitionPalette: rawRecipe.transitionPalette,
                directingOptions: rawRecipe.directingOptions,
                creativeSeed: rawRecipe.creativeSeed
            )
            let draft = PersonStoryEngine.buildRandomLocalStoryDraft(
                recipe: recipe,
                people: recognizedPeople,
                avoidSegmentKeys: randomStoryHistory.recentSegmentKeys
            )
            guard !draft.beats.isEmpty else { continue }
            randomStoryHistory.record(recipe: recipe, usedBeats: draft.beats)
            if firstDraft == nil {
                firstDraft = draft
                firstRecipe = recipe
            }
            personStoryDraft = draft
            selectedPersonIDs = recipe.selectedPersonIDs
            personStoryPrompt = recipe.prompt
            aiStoryOptions = recipe.directingOptions
            if saveCurrentClipStory(
                name: draft.title,
                note: "\(recipe.technique.title) · \(recipe.transitionPalette.title)"
            ) != nil {
                savedCount += 1
            }
        }

        if let firstDraft, let firstRecipe {
            personStoryDraft = firstDraft
            selectedPersonIDs = firstRecipe.selectedPersonIDs
            personStoryTemplate = .aiNarrative
            personStoryTransition = firstRecipe.transition
            personStoryPrompt = firstRecipe.prompt
            var restoredOptions = firstRecipe.directingOptions
            restoredOptions.sourceRange = userPreferredRange
            aiStoryOptions = restoredOptions
            lastRandomStoryConceptID = firstRecipe.concept.id
            personStoryError = nil
            personScanStatus = "랜덤 스타일 \(savedCount)종 생성 완료 (스토리 보관함에 자동 저장됨)"
        }
    }

    // MARK: - 스토리보드 세부 편집 & 타임라인 적용

    func addAppearanceToPersonStory(person: RecognizedPerson, segment: PersonAppearanceSegment) {
        var draft = personStoryDraft ?? PersonStoryDraft(
            title: "\(person.name) 스토리",
            template: personStoryTemplate,
            summary: "직접 구성한 인물 스토리"
        )
        let nextIndex = draft.beats.count + 1
        draft.beats.append(PersonStoryBeat(
            personID: person.id,
            personName: person.name,
            colorHex: person.colorHex,
            sourcePath: segment.sourcePath,
            sourceDuration: segment.sourceDuration,
            startTime: segment.startTime,
            endTime: segment.endTime,
            title: "장면 \(nextIndex) · \(person.name)",
            note: segment.transcriptSnippet,
            transition: draft.beats.isEmpty ? .none : personStoryTransition,
            faceFocusX: segment.averageFaceFocusX
        ))
        draft.summary = "\(draft.beats.count)개 장면 · 약 \(Int(draft.totalDuration.rounded()))초"
        personStoryDraft = draft
    }

    func movePersonStoryBeat(id: UUID, direction: Int) {
        guard var draft = personStoryDraft,
              let idx = draft.beats.firstIndex(where: { $0.id == id })
        else { return }
        let target = idx + direction
        guard target >= 0, target < draft.beats.count else { return }
        draft.beats.swapAt(idx, target)
        if !draft.beats.isEmpty {
            draft.beats[0].transition = .none
        }
        personStoryDraft = draft
    }

    func removePersonStoryBeat(id: UUID) {
        guard var draft = personStoryDraft else { return }
        draft.beats.removeAll { $0.id == id }
        if !draft.beats.isEmpty {
            draft.beats[0].transition = .none
        }
        draft.summary = "\(draft.beats.count)개 장면 · 약 \(Int(draft.totalDuration.rounded()))초"
        personStoryDraft = draft
    }

    /// 개별 스토리보드 장면의 길이를 중심 기준으로 앞뒤 대칭 조절(`deltaSeconds`: 예 +1.0 / -1.0)합니다.
    func adjustPersonStoryBeatDuration(id: UUID, deltaSeconds: TimeInterval) {
        guard var draft = personStoryDraft,
              let idx = draft.beats.firstIndex(where: { $0.id == id })
        else { return }
        var beat = draft.beats[idx]
        let center = (beat.startTime + beat.endTime) * 0.5
        let targetDuration = min(beat.sourceDuration, max(0.5, beat.duration + deltaSeconds))
        var newStart = max(0, center - targetDuration * 0.5)
        var newEnd = min(beat.sourceDuration, newStart + targetDuration)
        newStart = max(0, newEnd - targetDuration)
        beat.startTime = newStart
        beat.endTime = newEnd
        draft.beats[idx] = beat
        draft.summary = "\(draft.beats.count)개 장면 · 약 \(Int(draft.totalDuration.rounded()))초"
        personStoryDraft = draft
    }

    /// 특정 출연 구간이나 스토리 비트를 타임라인에서 즉시 찾아 미리보기합니다.
    func previewSourceTime(sourcePath: String, startTime: TimeInterval) {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        if let hit = placements.first(where: {
            $0.clip.sourcePath == sourcePath &&
            startTime >= $0.clip.sourceStart - 0.5 &&
            startTime <= $0.clip.sourceEnd + 0.5
        }) {
            let localOffset = max(0, startTime - hit.clip.sourceStart) / hit.clip.playbackRate
            seek(to: hit.timelineStart + localOffset)
            if !isPlaying { play() }
        }
    }

    /// 완성된 인물 스토리보드를 편집 타임라인에 1클릭 비파괴 적용합니다 (`⌘Z` 되돌리기 지원).
    func applyPersonStoryToTimeline(replaceTimeline: Bool = true) {
        guard let draft = personStoryDraft, !draft.beats.isEmpty else { return }
        let autoFrame = personStoryAutoFrame
        mutateProject(rebuildComposition: true) { proj in
            proj = PersonStoryEngine.applyStoryDraft(
                draft,
                to: proj,
                replaceTimeline: replaceTimeline,
                autoFrameFace: autoFrame
            )
        }
        selectedClipID = project.clips.first?.id
        fitTimelineToView()
        seek(to: 0)
        statusMessage = "인물 스토리 적용 완료: \(draft.beats.count)개 장면 · \(Int(draft.totalDuration.rounded()))초 (⌘Z 되돌리기)"
    }

    func updatePersonStoryBeatTransition(id: UUID, transition: VideoTransitionType) {
        guard var draft = personStoryDraft,
              let idx = draft.beats.firstIndex(where: { $0.id == id }) else { return }
        draft.beats[idx].transition = transition
        personStoryDraft = draft
    }

    // MARK: - 인물 스캔 결과 버전닝 저장 · 불러오기 · 복원

    var activePersonScanVersion: PersonScanVersion? {
        if let id = activePersonScanVersionID,
           let match = personScanVersions.first(where: { $0.id == id }) {
            return match
        }
        return personScanVersions.first
    }

    private func personScanVersionsFileURL(for mediaURL: URL) -> URL {
        let dir = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        return dir.appending(path: "person-scan-versions.json")
    }

    /// 영상 사이드카 폴더에서 저장된 인물 스캔 버전 이력을 불러오고, 원하면 마지막 활성 버전을 복원합니다.
    /// 기록이 100MB를 넘기도 해서 파일은 백그라운드에서 읽습니다. 그동안 `isLoadingPersonScans`가 켜지고 스캔·저장을 막아,
    /// 아직 읽지 못한 기록을 빈 목록으로 덮어쓰지 않게 합니다.
    func loadSavedPersonScanVersions(for mediaURL: URL, autoRestoreLatest: Bool = true) {
        cancelPersonScanLoad()
        personScanVersions = []
        activePersonScanVersionID = nil
        personScanNextVersionNumber = 1
        let fileURL = personScanVersionsFileURL(for: mediaURL)
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else { return }

        // 이전 영상의 인물이 새 영상의 것처럼 보이지 않게 비워 둡니다.
        personReclusterTask?.cancel()
        isReclusteringPeople = false
        applyRecognizedPeople([], preserveSelection: false)
        personStoryDraft = nil
        personScanStatus = "저장된 인물 기록을 불러오는 중…"
        isLoadingPersonScans = true
        let run = personScanLoadRun
        let pendingSave = personScanVersionSaveTask
        personScanLoadTask = Task { [weak self] in
            // 방금 저장하던 기록이 있으면 다 쓴 뒤에 읽습니다.
            await pendingSave?.value
            let archive = await Task.detached(priority: .userInitiated) { () -> PersonScanVersionArchive? in
                guard let data = try? Data(contentsOf: fileURL) else { return nil }
                return try? PersonScanVersionArchive.decode(data)
            }.value
            guard let self, self.personScanLoadRun == run else { return }
            self.isLoadingPersonScans = false
            self.personScanLoadTask = nil
            self.personScanStatus = ""
            if let archive { self.showPersonScanArchive(archive, autoRestoreLatest: autoRestoreLatest) }
        }
    }

    /// 읽던 기록을 버립니다. 늦게 끝나도 지금 프로젝트에 섞이지 않습니다.
    func cancelPersonScanLoad() {
        personScanLoadRun += 1
        personScanLoadTask = nil
        if isLoadingPersonScans { personScanStatus = "" }
        isLoadingPersonScans = false
    }

    /// 저장된 인물 기록을 다 읽을 때까지 기다립니다.
    func waitForPersonScans() async {
        while isLoadingPersonScans, let task = personScanLoadTask { await task.value }
    }

    private func showPersonScanArchive(_ archive: PersonScanVersionArchive, autoRestoreLatest: Bool) {
        personScanVersions = archive.versions
        activePersonScanVersionID = archive.activeVersion?.id
        personScanNextVersionNumber = archive.nextVersionNumber

        if autoRestoreLatest, let active = archive.activeVersion {
            applyPersonScanVersionSnapshot(active, updateStatus: true)
        }
    }

    /// 현재 인물 스캔 결과(병합·분리·이름·매핑·설정 포함)를 새 버전(`v1`, `v2`, `v3`…)으로 디스크에 저장합니다.
    @discardableResult
    func savePersonScanVersion(
        label: String? = nil,
        note: String = "",
        isAutoSaved: Bool = false,
        scannedMode: PersonRecognitionMode? = nil
    ) -> PersonScanVersion? {
        guard !isLoadingPersonScans else { return nil }
        guard !recognizedPeople.isEmpty else {
            if !isAutoSaved {
                personScanError = "저장할 스캔 결과가 없습니다. 먼저 인물 스캔을 실행하세요."
            }
            return nil
        }

        var archive = PersonScanVersionArchive(
            nextVersionNumber: personScanNextVersionNumber,
            activeVersionID: activePersonScanVersionID,
            versions: personScanVersions
        )
        let sourcePaths = Array(Set(project.clips.map(\.sourcePath))).sorted()
        let saved = archive.appendVersion(
            label: label,
            note: note,
            sourcePaths: sourcePaths,
            recognitionMode: scannedMode ?? personRecognitionMode,
            sensitivity: faceClusterSensitivity,
            capturePadSeconds: faceCapturePadSeconds,
            captureMinDuration: faceCaptureMinDuration,
            captureBoundaryMode: faceCaptureBoundaryMode,
            people: recognizedPeople,
            facePeople: lastFacePeople,
            voicePeople: lastVoicePeople,
            faceVoiceMappings: faceVoiceMappings,
            selectedPersonIDs: Array(selectedPersonIDs),
            isAutoSaved: isAutoSaved
        )

        personScanVersions = archive.versions
        activePersonScanVersionID = saved.id
        personScanNextVersionNumber = archive.nextVersionNumber
        persistPersonScanVersions(archive)

        if !isAutoSaved {
            personScanStatus = "\(saved.versionTag) '\(saved.label)' 저장 완료 (\(saved.personCount)명)"
            statusMessage = "인물 스캔 결과 \(saved.versionTag) 저장 완료"
        }
        return saved
    }

    /// 선택한 과거 버전 스냅샷으로 인물 목록·썸네일·매핑·스캔 설정을 즉시 복원합니다.
    func restorePersonScanVersion(id: UUID) {
        guard let version = personScanVersions.first(where: { $0.id == id }) else { return }
        activePersonScanVersionID = version.id
        applyPersonScanVersionSnapshot(version, updateStatus: true)

        let archive = PersonScanVersionArchive(
            nextVersionNumber: personScanNextVersionNumber,
            activeVersionID: activePersonScanVersionID,
            versions: personScanVersions
        )
        persistPersonScanVersions(archive)
        statusMessage = "인물 스캔 \(version.versionTag) '\(version.label)' 복원 완료"
    }

    func renamePersonScanVersion(id: UUID, label: String, note: String) {
        var archive = PersonScanVersionArchive(
            nextVersionNumber: personScanNextVersionNumber,
            activeVersionID: activePersonScanVersionID,
            versions: personScanVersions
        )
        archive.renameVersion(id: id, label: label, note: note)
        personScanVersions = archive.versions
        persistPersonScanVersions(archive)
    }

    func deletePersonScanVersion(id: UUID) {
        var archive = PersonScanVersionArchive(
            nextVersionNumber: personScanNextVersionNumber,
            activeVersionID: activePersonScanVersionID,
            versions: personScanVersions
        )
        archive.deleteVersion(id: id)
        personScanVersions = archive.versions
        activePersonScanVersionID = archive.activeVersionID
        persistPersonScanVersions(archive)
    }

    private func applyPersonScanVersionSnapshot(_ version: PersonScanVersion, updateStatus: Bool) {
        personRecognitionMode = version.recognitionMode
        faceClusterSensitivity = version.sensitivity
        faceCapturePadSeconds = version.capturePadSeconds
        faceCaptureMinDuration = version.captureMinDuration
        faceCaptureBoundaryMode = version.captureBoundaryMode
        lastFacePeople = version.facePeople
        lastVoicePeople = version.voicePeople
        faceVoiceMappings = version.faceVoiceMappings
        applyRecognizedPeople(version.people, preserveSelection: false)
        if !version.selectedPersonIDs.isEmpty {
            let valid = Set(version.people.map(\.id))
            let restoredSelection = Set(version.selectedPersonIDs).intersection(valid)
            if !restoredSelection.isEmpty {
                selectedPersonIDs = restoredSelection
            }
        }
        if updateStatus {
            personScanStatus = "\(version.versionTag) '\(version.label)' 불러옴 (\(version.personCount)명)"
        }
        buildLocalPersonStoryDraft()
    }

    private func persistPersonScanVersions(_ archive: PersonScanVersionArchive) {
        guard let mediaURL = primarySourceURL ?? project.clips.first?.sourceURL else { return }
        let fileURL = personScanVersionsFileURL(for: mediaURL)
        let previous = personScanVersionSaveTask
        personScanVersionSaveTask = Task { [weak self] in
            await previous?.value
            do {
                let data = try PersonScanVersionArchive.encode(archive)
                try await Task.detached(priority: .utility) {
                    let dir = fileURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try data.write(to: fileURL, options: .atomic)
                }.value
            } catch {
                guard let self else { return }
                self.personScanError = "스캔 버전 저장 실패: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - 인물 설정 · 민감도 기본값 및 사용자 프리셋 저장

    private static let personDefaultPrefsKey = "personStory.defaultPreferences.v1"
    private static let personCustomPresetsKey = "personStory.customPresets.v1"

    var currentPersonCapturePreferences: PersonCapturePreferences {
        PersonCapturePreferences(
            recognitionMode: personRecognitionMode,
            sensitivity: faceClusterSensitivity,
            capturePadSeconds: faceCapturePadSeconds,
            captureMinDuration: faceCaptureMinDuration,
            captureBoundaryMode: faceCaptureBoundaryMode,
            storyTargetDuration: personStoryTargetDuration,
            storyTransition: personStoryTransition,
            storyAutoFrame: personStoryAutoFrame
        )
    }

    func loadSavedPersonSettingsDefaults() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.personDefaultPrefsKey),
           let prefs = try? JSONDecoder().decode(PersonCapturePreferences.self, from: data) {
            applyPersonCapturePreferences(prefs, recluster: false)
        }
        if let presetData = defaults.data(forKey: Self.personCustomPresetsKey),
           let decoded = try? JSONDecoder().decode([PersonCaptureSettingsPreset].self, from: presetData) {
            savedPersonSettingsPresets = decoded
        }
    }

    func saveCurrentPersonSettingsAsDefault(silent: Bool = false) {
        let prefs = currentPersonCapturePreferences
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: Self.personDefaultPrefsKey)
        }
        if !silent {
            personSettingsSavedNotice = String(
                format: "기본값 저장됨 (민감도 %.2f · %@)",
                prefs.sensitivity,
                prefs.captureBoundaryMode.title
            )
            statusMessage = "인물 설정 · 민감도(\(String(format: "%.2f", prefs.sensitivity)))를 기본값으로 저장했습니다."
        }
    }

    @discardableResult
    func savePersonSettingsPreset(name: String) -> PersonCaptureSettingsPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "내 설정 #\(savedPersonSettingsPresets.count + 1)" : trimmed
        let prefs = currentPersonCapturePreferences
        let preset = PersonCaptureSettingsPreset(name: resolvedName, preferences: prefs, isBuiltIn: false)

        if let idx = savedPersonSettingsPresets.firstIndex(where: { $0.name == resolvedName }) {
            savedPersonSettingsPresets[idx] = preset
        } else {
            savedPersonSettingsPresets.insert(preset, at: 0)
        }
        persistCustomPersonSettingsPresets()
        saveCurrentPersonSettingsAsDefault(silent: true)
        personSettingsSavedNotice = "프리셋 '\(resolvedName)' 저장 완료"
        statusMessage = "인물 설정 프리셋 '\(resolvedName)' 저장 완료"
        return preset
    }

    func applyPersonSettingsPreset(_ preset: PersonCaptureSettingsPreset) {
        applyPersonCapturePreferences(preset.preferences, recluster: true)
        saveCurrentPersonSettingsAsDefault(silent: true)
        personSettingsSavedNotice = "프리셋 '\(preset.name)' 적용됨"
        statusMessage = "인물 설정 프리셋 '\(preset.name)'을(를) 적용했습니다."
    }

    func deletePersonSettingsPreset(id: UUID) {
        savedPersonSettingsPresets.removeAll { $0.id == id }
        persistCustomPersonSettingsPresets()
    }

    private func applyPersonCapturePreferences(_ prefs: PersonCapturePreferences, recluster: Bool) {
        personRecognitionMode = prefs.recognitionMode
        faceClusterSensitivity = prefs.sensitivity
        faceCapturePadSeconds = prefs.capturePadSeconds
        faceCaptureMinDuration = prefs.captureMinDuration
        faceCaptureBoundaryMode = prefs.captureBoundaryMode
        personStoryTargetDuration = prefs.storyTargetDuration
        personStoryTransition = prefs.storyTransition
        personStoryAutoFrame = prefs.storyAutoFrame
        if recluster && (!lastFaceSamples.isEmpty || !lastVoiceSamples.isEmpty) {
            reclusterDetectedFaces()
        }
    }

    private func persistCustomPersonSettingsPresets() {
        if let data = try? JSONEncoder().encode(savedPersonSettingsPresets) {
            UserDefaults.standard.set(data, forKey: Self.personCustomPresetsKey)
        }
    }

    // MARK: - 말하는 사람별 음성 분리 (멀티 오디오 트랙 배치 & WAV 파일 내보내기)

    func cancelSpeakerAudioSeparation() {
        jobRuns[.stems] = nil
        speakerSeparationTask?.cancel()
        speakerSeparationTask = nil
        isSeparatingSpeakerAudio = false
        speakerSeparationStatus = "음성 분리가 취소되었습니다."
    }

    func togglePreviewSpeakerStem(_ stem: SpeakerAudioStemResult) {
        if previewingSpeakerStemID == stem.id {
            stopSpeakerStemPreview()
            return
        }
        stopSpeakerStemPreview()
        let p = AVPlayer(url: stem.fileURL)
        p.volume = 1.0
        p.isMuted = false
        speakerStemPreviewPlayer = p
        previewingSpeakerStemID = stem.id
        p.play()
    }

    func stopSpeakerStemPreview() {
        speakerStemPreviewPlayer?.pause()
        speakerStemPreviewPlayer = nil
        previewingSpeakerStemID = nil
    }

    /// 선택된 화자(또는 전체 인식 인물)의 음성을 개별 WAV 스템으로 분리하고, 옵션에 따라 타임라인의 독립 오디오 트랙(A2, A3…)에 자동 배치합니다.
    func separateSpeakerVoices(
        targetPersonIDs: Set<UUID>? = nil,
        mode: SpeakerAudioStemMode = .timelineAligned,
        applyToTimeline: Bool = true,
        customOutputDirectory: URL? = nil
    ) {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        guard !placements.isEmpty else {
            speakerSeparationError = "음성을 분리할 타임라인 클립이 없습니다."
            return
        }

        let chosenPeople: [RecognizedPerson]
        if let ids = targetPersonIDs, !ids.isEmpty {
            chosenPeople = recognizedPeople.filter { ids.contains($0.id) }
        } else if !selectedPersonIDs.isEmpty {
            chosenPeople = recognizedPeople.filter { selectedPersonIDs.contains($0.id) }
        } else {
            chosenPeople = recognizedPeople
        }

        stopSpeakerStemPreview()
        jobRuns[.stems] = nil
        speakerSeparationTask?.cancel()
        isSeparatingSpeakerAudio = true
        speakerSeparationProgress = 0.02
        speakerSeparationError = nil

        let projectID = project.id
        let attenuation = Float(speakerSeparationBackgroundAttenuation)
        let muteV1 = speakerSeparationMuteOriginalV1
        let includeResidual = speakerSeparationIncludeResidual
        let transcripts = buildSourceTranscriptMap()
        let sensitivity = Float(faceClusterSensitivity)
        let minDur = faceCaptureMinDuration
        let padSec = faceCapturePadSeconds
        let boundaryMode = faceCaptureBoundaryMode

        let outputDir: URL
        if let customOutputDirectory {
            outputDir = customOutputDirectory
        } else {
            let baseDir = primarySourceURL.map {
                MediaSidecarStore.existingResultsDirectoryURL(for: $0) ?? MediaSidecarStore.directoryURL(for: $0)
            } ?? FileManager.default.temporaryDirectory
            outputDir = baseDir.appendingPathComponent("SpeakerStems", isDirectory: true)
        }

        let runID = UUID()
        jobRuns[.stems] = runID
        let input = project
        speakerSeparationTask = Task(priority: .utility) { [weak self] in
            guard let self, self.jobRuns[.stems] == runID else { return }
            defer {
                if self.jobRuns[.stems] == runID {
                    self.jobRuns[.stems] = nil
                    self.isSeparatingSpeakerAudio = false
                    self.speakerSeparationTask = nil
                }
            }
            do {
                var speakersToSeparate = chosenPeople
                // 아직 인물/목소리 스캔이 안 되어 있으면 자동으로 목소리 화자 분리 스캔을 먼저 실행
                if speakersToSeparate.isEmpty {
                    self.speakerSeparationStatus = "화자 목소리 구간을 먼저 분석하는 중…"
                    var seenPaths: Set<String> = []
                    let voiceSources = placements.compactMap { p -> VoiceRecognitionService.ScanSource? in
                        guard seenPaths.insert(p.clip.sourcePath).inserted else { return nil }
                        return VoiceRecognitionService.ScanSource(path: p.clip.sourcePath, duration: p.clip.sourceDuration)
                    }
                    let voiceSamples = try await VoiceRecognitionService.shared.scanVoices(
                        sources: voiceSources,
                        transcriptsBySource: transcripts,
                        onProgress: { [weak self] prog, msg in
                            Task { @MainActor [weak self] in
                                guard self?.jobRuns[.stems] == runID else { return }
                                self?.speakerSeparationProgress = prog * 0.35
                                self?.speakerSeparationStatus = "[화자 분석] \(msg)"
                            }
                        }
                    )
                    guard !Task.isCancelled else { return }
                    self.lastVoiceSamples = voiceSamples
                    let clustered = PersonStoryEngine.clusterVoices(
                        voiceSamples,
                        distanceThreshold: sensitivity,
                        minAppearanceDuration: minDur,
                        padSeconds: padSec,
                        boundaryMode: boundaryMode,
                        transcriptsBySource: transcripts
                    )
                    guard !clustered.isEmpty else {
                        throw VideoLingoError.modelUnavailable("영상에서 분리할 수 있는 발화(목소리) 구간을 찾지 못했습니다.")
                    }
                    try Task.checkCancellation()
                    guard self.project.id == input.id else { return }
                    self.lastVoicePeople = clustered
                    self.applyRecognizedPeople(clustered, preserveSelection: false)
                    speakersToSeparate = clustered
                }

                let stems = try await SpeakerAudioSeparationService.shared.separate(
                    placements: placements,
                    people: speakersToSeparate,
                    mode: mode,
                    backgroundAttenuation: attenuation,
                    includeResidual: includeResidual,
                    outputDirectory: outputDir,
                    onProgress: { [weak self] prog, msg in
                        Task { @MainActor [weak self] in
                            guard self?.jobRuns[.stems] == runID else { return }
                            self?.speakerSeparationProgress = prog
                            self?.speakerSeparationStatus = msg
                        }
                    }
                )
                guard !Task.isCancelled, self.project.id == projectID else { return }

                self.separatedSpeakerStems = stems

                if applyToTimeline && mode == .timelineAligned {
                    guard Self.sameTiming(input.clips, self.project.clips), input.audioTracks == self.project.audioTracks else {
                        throw VideoLingoError.modelUnavailable("분리 파일은 생성했지만 편집 구간이나 오디오가 변경되어 트랙은 교체하지 않았습니다.")
                    }
                    var next = self.project
                    // 기존에 생성된 화자 분리 트랙이 있으면 깔끔하게 교체
                    next.audioTracks.removeAll { $0.displayName.hasPrefix("🎙️ ") }
                    for stem in stems {
                        let track = AudioBGMTrack(
                            sourcePath: stem.fileURL.path(percentEncoded: false),
                            displayName: "🎙️ \(stem.speakerName)",
                            sourceDuration: stem.duration,
                            timelineStart: 0,
                            volume: 1.0,
                            isLooping: false,
                            fadeInDuration: 0,
                            fadeOutDuration: 0,
                            duckDuringSubtitles: false
                        )
                        next = EditTimelineEngine.addAudio(track, to: nil, in: next)
                    }
                    if muteV1 {
                        for idx in next.clips.indices {
                            next.clips[idx].isMuted = true
                        }
                    }
                    self.commitProject(next, rebuildComposition: true)
                    self.statusMessage = "🎙️ 화자 \(stems.count)명 음성을 타임라인 개별 오디오 트랙으로 분리했습니다 (⌘Z 되돌리기)."
                } else if let customOutputDirectory {
                    NSWorkspace.shared.activateFileViewerSelecting(stems.map(\.fileURL))
                    self.statusMessage = "🎙️ 화자 \(stems.count)명 오디오 파일을 '\(customOutputDirectory.lastPathComponent)'에 저장했습니다."
                }

                self.isSeparatingSpeakerAudio = false
                self.speakerSeparationProgress = 1.0
                self.speakerSeparationStatus = "화자 \(stems.count)개 음성 트랙 분리 완료!"
            } catch is CancellationError {
                guard self.jobRuns[.stems] == runID else { return }
                self.isSeparatingSpeakerAudio = false
            } catch {
                guard self.jobRuns[.stems] == runID else { return }
                self.isSeparatingSpeakerAudio = false
                self.speakerSeparationError = error.localizedDescription
                self.speakerSeparationStatus = ""
            }
        }
    }

    /// 화자별 분리 음성을 사용자가 선택한 폴더에 WAV 파일로 일괄 내보냅니다.
    func exportSeparatedSpeakerStemsWithPanel(
        targetPersonIDs: Set<UUID>? = nil,
        mode: SpeakerAudioStemMode
    ) {
        let panel = NSOpenPanel()
        panel.title = "화자별 분리 음성(.wav)을 저장할 폴더를 선택하세요"
        panel.prompt = "여기에 저장"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        separateSpeakerVoices(
            targetPersonIDs: targetPersonIDs,
            mode: mode,
            applyToTimeline: false,
            customOutputDirectory: folder
        )
    }

    // MARK: - 만들어진 클립 스토리 저장 · 관리 보관함

    private func savedClipStoriesFileURL(for mediaURL: URL) -> URL {
        let dir = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        return dir.appending(path: "saved-clip-stories.json")
    }

    func loadSavedClipStories(for mediaURL: URL) {
        let fileURL = savedClipStoriesFileURL(for: mediaURL)
        guard let data = try? Data(contentsOf: fileURL),
              let lib = try? SavedClipStoryLibrary.decode(data) else {
            savedClipStories = []
            activeSavedClipStoryID = nil
            return
        }
        savedClipStories = lib.stories
        if let activeID = activeSavedClipStoryID, !savedClipStories.contains(where: { $0.id == activeID }) {
            activeSavedClipStoryID = nil
        }
    }

    @discardableResult
    func saveCurrentClipStory(name: String? = nil, note: String = "") -> SavedClipStory? {
        guard let draft = personStoryDraft, !draft.beats.isEmpty else {
            personStoryError = "저장할 클립 스토리보드가 없습니다. 먼저 스토리를 생성하세요."
            return nil
        }
        var lib = SavedClipStoryLibrary(stories: savedClipStories)
        let saved = lib.save(
            draft: draft,
            name: name,
            note: note,
            autoFrameFace: personStoryAutoFrame
        )
        savedClipStories = lib.stories
        activeSavedClipStoryID = saved.id
        persistSavedClipStories(lib)
        statusMessage = "클립 스토리 '\(saved.name)' 저장 완료 (\(saved.beatCount)장면 · \(Int(saved.totalDuration.rounded()))초)"
        return saved
    }

    func loadSavedClipStory(id: UUID) {
        guard let story = savedClipStories.first(where: { $0.id == id }) else { return }
        personStoryDraft = story.draft
        personStoryAutoFrame = story.autoFrameFace
        activeSavedClipStoryID = story.id
        statusMessage = "저장된 클립 스토리 '\(story.name)'을(를) 스토리보드로 불러왔습니다."
    }

    func applySavedClipStoryToTimeline(id: UUID, replaceTimeline: Bool = true) {
        guard let story = savedClipStories.first(where: { $0.id == id }) else { return }
        personStoryDraft = story.draft
        personStoryAutoFrame = story.autoFrameFace
        activeSavedClipStoryID = story.id
        applyPersonStoryToTimeline(replaceTimeline: replaceTimeline)
    }

    func duplicateSavedClipStory(id: UUID) {
        var lib = SavedClipStoryLibrary(stories: savedClipStories)
        guard let copy = lib.duplicate(id: id) else { return }
        savedClipStories = lib.stories
        persistSavedClipStories(lib)
        statusMessage = "클립 스토리 '\(copy.name)' 복제 완료"
    }

    func renameSavedClipStory(id: UUID, name: String, note: String) {
        var lib = SavedClipStoryLibrary(stories: savedClipStories)
        lib.rename(id: id, name: name, note: note)
        savedClipStories = lib.stories
        persistSavedClipStories(lib)
    }

    func togglePinSavedClipStory(id: UUID) {
        var lib = SavedClipStoryLibrary(stories: savedClipStories)
        lib.togglePin(id: id)
        savedClipStories = lib.stories
        persistSavedClipStories(lib)
    }

    func deleteSavedClipStory(id: UUID) {
        var lib = SavedClipStoryLibrary(stories: savedClipStories)
        lib.delete(id: id)
        savedClipStories = lib.stories
        if activeSavedClipStoryID == id {
            activeSavedClipStoryID = nil
        }
        persistSavedClipStories(lib)
    }

    private func persistSavedClipStories(_ library: SavedClipStoryLibrary) {
        guard let mediaURL = primarySourceURL ?? project.clips.first?.sourceURL else { return }
        let fileURL = savedClipStoriesFileURL(for: mediaURL)
        let previous = savedClipStoriesSaveTask
        savedClipStoriesSaveTask = Task { [weak self] in
            await previous?.value
            do {
                let data = try SavedClipStoryLibrary.encode(library)
                try await Task.detached(priority: .utility) {
                    let dir = fileURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try data.write(to: fileURL, options: .atomic)
                }.value
            } catch {
                guard let self else { return }
                self.personStoryError = "클립 스토리 저장 실패: \(error.localizedDescription)"
            }
        }
    }
}
