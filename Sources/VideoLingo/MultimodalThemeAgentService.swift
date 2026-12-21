import AVFoundation
import Foundation
import VideoLingoCore

/// 5축 멀티모달 분석(영상 · 얼굴/참여자 · 배경 · 음성/BGM · 텍스트) 및 다중 테마 결과물 생성·일괄 내보내기 서비스입니다.
enum MultimodalThemeAgentService {

    static func analyze(
        project: VideoEditProject,
        recognizedPeople: [RecognizedPerson],
        bgmBankItems: [EditorBankItem],
        appModel: AppModel,
        aiEditPreference: AIEditLLMPreference,
        useVisionLLM: Bool = false,
        onProgress: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> (report: MultimodalAnalysisReport, suggestions: [MultimodalEditSuggestion], index: FootageIndex) {
        guard let firstClip = project.clips.first else {
            throw VideoLingoError.modelUnavailable("분석할 영상 클립이 타임라인에 없습니다.")
        }

        // 1) 오디오 무음 · 장면 전환 · 얼굴 프레이밍 · 비트 분석
        await onProgress(0.15, "음성(무음·리듬) 및 장면 전환 신호 분석 중…")
        let signals = try? await VideoEditSignalAnalyzer.shared.analyze(
            url: firstClip.sourceURL,
            duration: max(1, firstClip.sourceDuration),
            includeFaceFraming: true,
            onStatus: { msg in
                Task { @MainActor in onProgress(0.28, msg) }
            }
        )
        try Task.checkCancellation()

        // 2) 영상 샷 · 배경/조명 · 인물 분포 인덱싱 (Apple Vision + 선택적 VLM)
        await onProgress(0.45, "영상 샷 · 화면 글자 OCR · 배경 · 조명 분석 중…")
        var visionPair: (client: ExternalLLMClient, label: String)?
        if useVisionLLM,
           let llm = try? await AIEditPlannerService.resolveLLM(preference: aiEditPreference, appModel: appModel) {
            visionPair = FootageIndexService.visionClient(for: llm, modelOverride: "")
        }

        let footageIndex: FootageIndex
        if visionPair == nil, var existing = project.footageIndex,
           existing.cards.allSatisfy({ $0.screenSamples != nil }), await FootageIndexService.isCurrent(project) {
            existing.cards = FootageIndexer.attachingDialogue(to: existing.cards, project: project)
            footageIndex = existing
        } else {
            footageIndex = try await FootageIndexService.build(project: project, vision: visionPair) { msg in
                onProgress(0.68, msg)
            }
        }
        try Task.checkCancellation()

        // 3) 5축 통합 리포트 집계 + 맞춤 편집 제안 생성
        await onProgress(0.88, "얼굴·참여자 · 배경 · BGM · 텍스트 5축 종합 진단 중…")
        let report = MultimodalReportBuilder.build(
            project: project,
            signals: signals,
            footageIndex: footageIndex,
            recognizedPeople: recognizedPeople,
            bgmBankItems: bgmBankItems
        )
        let suggestions = MultimodalSuggestionEngine.generateSuggestions(from: report, project: project)
        await onProgress(1.0, "5축 멀티모달 분석 완료 (\(suggestions.count)개 맞춤 제안)")
        return (report, suggestions, footageIndex)
    }

    static func generateVariants(
        report: MultimodalAnalysisReport,
        baseProject: VideoEditProject,
        options: ThemedGenerationOptions,
        bgmBankItems: [EditorBankItem],
        appModel: AppModel,
        aiEditPreference: AIEditLLMPreference,
        onProgress: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> [ThemedEditVariant] {
        let themes = options.selectedThemes.isEmpty ? [.viralShorts, .varietyHighlight, .cinematicVlog] : options.selectedThemes
        var llmPlans: [CreativeEditTheme: LLMThemePlanItem] = [:]
        var engineLabel = "5축 멀티모달 분석 엔진"

        // 선택적 LLM 디렉터 호출 (실패하거나 미설정이면 결정론적 5축 엔진으로 안전 폴백)
        if options.useLLMDirector {
            await onProgress(0.18, "AI 디렉터가 \(themes.count)개 테마 연출안을 구성하는 중…")
            if let llm = try? await AIEditPlannerService.resolveLLM(preference: aiEditPreference, appModel: appModel) {
                let system = MultimodalThemePromptBuilder.systemPrompt
                let userPrompt = MultimodalThemePromptBuilder.buildUserPrompt(report: report, options: options)
                if let fitted = try? await llm.fittedPrompt(system: system, user: userPrompt) {
                    let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 1)
                    if let raw = try? await client.complete(
                        instructions: system,
                        prompt: fitted,
                        maximumTokens: min(1400, llm.maxOutputTokens)
                    ) {
                        let parsed = MultimodalThemePromptBuilder.parseLLMResponse(raw, totalDuration: baseProject.totalDuration)
                        if !parsed.isEmpty {
                            llmPlans = parsed
                            engineLabel = "\(llm.displayLabel) + 5축 분석"
                        }
                    }
                }
            }
        }

        try Task.checkCancellation()
        var variants: [ThemedEditVariant] = []
        for (idx, theme) in themes.enumerated() {
            try Task.checkCancellation()
            let frac = 0.35 + 0.60 * (Double(idx) / Double(max(1, themes.count)))
            await onProgress(frac, "테마 '\(theme.title)' 결과물 생성 중 (\(idx + 1)/\(themes.count))…")
            let plan = llmPlans[theme]
            let variant = MultimodalThemeBuilder.buildVariant(
                theme: theme,
                report: report,
                baseProject: baseProject,
                options: options,
                bgmBankItems: bgmBankItems,
                llmSelectedRanges: plan?.keepRanges,
                llmTitle: plan?.title,
                llmRationale: plan?.rationale,
                engineLabel: engineLabel
            )
            variants.append(variant)
        }

        await onProgress(1.0, "\(variants.count)개 테마 결과물 생성 완료")
        return variants
    }

    static func batchExport(
        variants: [ThemedEditVariant],
        baseName: String,
        toDirectory directoryURL: URL,
        onProgress: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> [URL] {
        guard !variants.isEmpty else { return [] }
        let safeBase = baseName.isEmpty ? "VAutoLang" : baseName
        let exporter = VideoEditExporter()
        var exportedURLs: [URL] = []

        for (idx, variant) in variants.enumerated() {
            try Task.checkCancellation()
            let fileName = "\(safeBase)_\(variant.theme.shortTag).mp4"
            let dest = directoryURL.appending(path: fileName)
            let baseFrac = Double(idx) / Double(variants.count)
            let spanFrac = 1.0 / Double(variants.count)
            await onProgress(baseFrac, "[\(idx + 1)/\(variants.count)] '\(variant.theme.title)' 내보내기 시작…")

            var exportProject = variant.project
            if exportProject.exportOptions.mode == .subtitleOnly {
                exportProject.exportOptions.mode = .burnInMP4
            }
            let outURL = try await exporter.export(project: exportProject, to: dest) { p, msg in
                Task { @MainActor in
                    onProgress(baseFrac + p * spanFrac, "[\(idx + 1)/\(variants.count)] \(variant.theme.shortTag): \(msg)")
                }
            }
            exportedURLs.append(outURL)
        }

        await onProgress(1.0, "\(exportedURLs.count)개 테마 영상 일괄 내보내기 완료")
        return exportedURLs
    }
}
