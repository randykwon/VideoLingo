import AppKit
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - VideoEditorModel + 5축 멀티모달 분석 · 다중 테마 편집 에이전트

extension VideoEditorModel {

    func runMultimodalAnalysis(appModel: AppModel, useVisionLLM: Bool = false) {
        guard !project.clips.isEmpty else {
            multimodalAgentError = "분석할 영상 클립이 타임라인에 없습니다."
            return
        }
        multimodalAgentTask?.cancel()
        isRunningMultimodalAgent = true
        multimodalAgentProgress = 0.05
        multimodalAgentStatus = "5축 멀티모달 분석 준비 중…"
        multimodalAgentError = nil

        let projSnapshot = project
        let peopleSnapshot = recognizedPeople
        let bgmSnapshot = EditorAssetBankManager.shared.items.filter { $0.kind == .bgm }
        let llmPref = aiEditPreference

        multimodalAgentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await MultimodalThemeAgentService.analyze(
                    project: projSnapshot,
                    recognizedPeople: peopleSnapshot,
                    bgmBankItems: bgmSnapshot,
                    appModel: appModel,
                    aiEditPreference: llmPref,
                    useVisionLLM: useVisionLLM,
                    onProgress: { [weak self] frac, msg in
                        self?.multimodalAgentProgress = frac
                        self?.multimodalAgentStatus = msg
                    }
                )
                self.multimodalReport = result.report
                self.multimodalSuggestions = result.suggestions
                self.isRunningMultimodalAgent = false
                self.statusMessage = "5축 멀티모달 분석 완료 — 맞춤 제안 \(result.suggestions.count)개 도출"
            } catch is CancellationError {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentStatus = "분석이 취소되었습니다."
            } catch {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentError = error.localizedDescription
            }
        }
    }

    func toggleMultimodalSuggestionSelection(id: UUID) {
        guard let idx = multimodalSuggestions.firstIndex(where: { $0.id == id }) else { return }
        multimodalSuggestions[idx].isSelected.toggle()
    }

    func applyMultimodalSuggestion(_ suggestion: MultimodalEditSuggestion, appModel: AppModel) {
        applyMultimodalSuggestions([suggestion], appModel: appModel)
    }

    func applySelectedMultimodalSuggestions(appModel: AppModel) {
        let picked = multimodalSuggestions.filter(\.isSelected)
        guard !picked.isEmpty else {
            multimodalAgentError = "적용할 제안을 하나 이상 선택해 주세요."
            return
        }
        applyMultimodalSuggestions(picked, appModel: appModel)
    }

    private func applyMultimodalSuggestions(_ list: [MultimodalEditSuggestion], appModel: AppModel) {
        multimodalAgentError = nil
        let allActions = list.flatMap(\.actions)
        let bgmSuggestion = list.first(where: { $0.attachBGMPath != nil })

        Task { [weak self] in
            guard let self else { return }
            if !allActions.isEmpty {
                _ = await EditAgentService.execute(actions: allActions, on: self, appModel: appModel)
            }
            if let bgmPath = bgmSuggestion?.attachBGMPath {
                let bgmName = bgmSuggestion?.attachBGMName ?? URL(fileURLWithPath: bgmPath).deletingPathExtension().lastPathComponent
                let duration = EditorAssetBankManager.shared.items.first(where: { $0.sourcePath == bgmPath })?.duration ?? 60
                self.mutateProject(rebuildComposition: true) { proj in
                    proj.bgmTrack = AudioBGMTrack(
                        sourcePath: bgmPath,
                        displayName: bgmName,
                        sourceDuration: max(5, duration),
                        timelineStart: 0,
                        volume: 0.25,
                        isLooping: true,
                        fadeInDuration: 0.8,
                        fadeOutDuration: 1.5,
                        duckDuringSubtitles: true,
                        duckingFactor: 0.28
                    )
                }
            }
            self.statusMessage = "맞춤 편집 제안 \(list.count)건을 타임라인에 적용했습니다 (⌘Z 되돌리기)."
        }
    }

    func generateMultimodalThemedVariants(options: ThemedGenerationOptions, appModel: AppModel) {
        guard let report = multimodalReport else {
            multimodalAgentError = "먼저 1단계 멀티모달 통합 분석을 실행해 주세요."
            return
        }
        guard !options.selectedThemes.isEmpty else {
            multimodalAgentError = "생성할 테마를 하나 이상 선택해 주세요."
            return
        }

        multimodalAgentTask?.cancel()
        isRunningMultimodalAgent = true
        multimodalAgentProgress = 0.05
        multimodalAgentStatus = "다중 테마 결과물 생성 준비 중…"
        multimodalAgentError = nil

        // 테마 적용 전 원본 타임라인 백업(최초 1회)
        if projectSnapshotBeforeThemeAgent == nil {
            projectSnapshotBeforeThemeAgent = project
        }
        let baseProject = projectSnapshotBeforeThemeAgent ?? project
        let bgmSnapshot = EditorAssetBankManager.shared.items.filter { $0.kind == .bgm }
        let llmPref = aiEditPreference

        multimodalAgentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let variants = try await MultimodalThemeAgentService.generateVariants(
                    report: report,
                    baseProject: baseProject,
                    options: options,
                    bgmBankItems: bgmSnapshot,
                    appModel: appModel,
                    aiEditPreference: llmPref,
                    onProgress: { [weak self] frac, msg in
                        self?.multimodalAgentProgress = frac
                        self?.multimodalAgentStatus = msg
                    }
                )
                self.themedEditVariants = variants
                self.isRunningMultimodalAgent = false
                self.statusMessage = "\(variants.count)개 테마 결과물을 생성했습니다. 원하는 테마를 눌러 바로 비교·적용하세요."
            } catch is CancellationError {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentStatus = "테마 생성이 취소되었습니다."
            } catch {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentError = error.localizedDescription
            }
        }
    }

    func applyThemedVariant(_ variant: ThemedEditVariant) {
        if projectSnapshotBeforeThemeAgent == nil {
            projectSnapshotBeforeThemeAgent = project
        }
        commitProject(variant.project, rebuildComposition: true)
        activeThemedVariantID = variant.id
        statusMessage = "🎨 테마 '\(variant.title)'을(를) 타임라인에 적용했습니다 (언제든 다른 테마 전환 또는 원본 복원 가능)."
    }

    func restoreBeforeThemeAgent() {
        guard let snapshot = projectSnapshotBeforeThemeAgent else { return }
        commitProject(snapshot, rebuildComposition: true)
        activeThemedVariantID = nil
        statusMessage = "테마 적용 이전의 원본 타임라인으로 복원했습니다."
    }

    func batchExportThemedVariants(_ variants: [ThemedEditVariant]) {
        guard !variants.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "다중 테마 MP4 일괄 내보내기 폴더 선택"
        panel.prompt = "이 폴더에 \(variants.count)개 내보내기"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }

        let baseName = project.clips.first?.sourceURL.deletingPathExtension().lastPathComponent ?? "VAutoLang"
        multimodalAgentTask?.cancel()
        isRunningMultimodalAgent = true
        multimodalAgentProgress = 0.02
        multimodalAgentStatus = "\(variants.count)개 테마 MP4 일괄 내보내기 시작…"
        multimodalAgentError = nil

        multimodalAgentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let urls = try await MultimodalThemeAgentService.batchExport(
                    variants: variants,
                    baseName: baseName,
                    toDirectory: dirURL,
                    onProgress: { [weak self] frac, msg in
                        self?.multimodalAgentProgress = frac
                        self?.multimodalAgentStatus = msg
                    }
                )
                self.isRunningMultimodalAgent = false
                self.statusMessage = "✅ \(urls.count)개 테마 영상을 '\(dirURL.lastPathComponent)' 폴더에 저장했습니다."
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            } catch is CancellationError {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentStatus = "일괄 내보내기가 취소되었습니다."
            } catch {
                self.isRunningMultimodalAgent = false
                self.multimodalAgentError = error.localizedDescription
            }
        }
    }

    func cancelMultimodalAgent() {
        multimodalAgentTask?.cancel()
        multimodalAgentTask = nil
        isRunningMultimodalAgent = false
        multimodalAgentStatus = "작업을 취소했습니다."
    }
}
