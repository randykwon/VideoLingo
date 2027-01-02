import Foundation
import VideoLingoCore

// MARK: - VideoEditorModel + 1단계 전문 수동 편집 (키프레임 · 속도 곡선 · 마스크/블렌딩 · 역재생/프리즈 · 흔들림 보정)

extension VideoEditorModel {

    /// 현재 플레이헤드 위치의 클립과 클립 내 정규화 시각(0.0~1.0)을 반환합니다.
    var activePlayheadClipNormalizedTime: (clip: VideoClipSegment, normalizedTime: Double)? {
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, placements: clipPlacements) else {
            return nil
        }
        let dur = max(0.05, located.placement.clip.effectiveDuration)
        let localTime = max(0, currentTime - located.placement.timelineStart)
        let norm = min(1.0, max(0.0, localTime / dur))
        return (located.placement.clip, norm)
    }

    /// 현재 플레이헤드 시점에서 실시간 프리뷰에 적용할 키프레임 변환값입니다.
    var activePreviewKeyframeTransform: EvaluatedClipTransform {
        guard let info = activePlayheadClipNormalizedTime,
              !info.clip.keyframes.isEmpty else {
            return .identity
        }
        return ClipKeyframeEvaluator.evaluate(keyframes: info.clip.keyframes, at: info.normalizedTime)
    }

    /// 현재 플레이헤드 시점에서 실시간 프리뷰에 적용할 마스크 설정입니다.
    var activePreviewClipMask: ClipMaskConfig? {
        guard let info = activePlayheadClipNormalizedTime,
              let mask = info.clip.mask,
              mask.isActive else { return nil }
        return mask
    }

    // MARK: - 1) 키프레임 조작

    func upsertKeyframe(
        clipID: UUID,
        normalizedTime: Double,
        scale: Double? = nil,
        offsetX: Double? = nil,
        offsetY: Double? = nil,
        rotationDegrees: Double? = nil,
        opacity: Double? = nil,
        easing: KeyframeEasing? = nil
    ) {
        let clampedT = min(1.0, max(0.0, normalizedTime))
        updateClip(id: clipID) { clip in
            if let existingIdx = clip.keyframes.firstIndex(where: { abs($0.normalizedTime - clampedT) < 0.015 }) {
                if let scale { clip.keyframes[existingIdx].scale = min(3.0, max(0.2, scale)) }
                if let offsetX { clip.keyframes[existingIdx].offsetX = min(1.0, max(-1.0, offsetX)) }
                if let offsetY { clip.keyframes[existingIdx].offsetY = min(1.0, max(-1.0, offsetY)) }
                if let rotationDegrees { clip.keyframes[existingIdx].rotationDegrees = min(180, max(-180, rotationDegrees)) }
                if let opacity { clip.keyframes[existingIdx].opacity = min(1.0, max(0.0, opacity)) }
                if let easing { clip.keyframes[existingIdx].easing = easing }
            } else {
                let eval = ClipKeyframeEvaluator.evaluate(keyframes: clip.keyframes, at: clampedT)
                let kf = ClipTransformKeyframe(
                    normalizedTime: clampedT,
                    scale: scale ?? eval.scale,
                    offsetX: offsetX ?? eval.offsetX,
                    offsetY: offsetY ?? eval.offsetY,
                    rotationDegrees: rotationDegrees ?? eval.rotationDegrees,
                    opacity: opacity ?? eval.opacity,
                    easing: easing ?? .easeInOut
                )
                clip.keyframes.append(kf)
                clip.keyframes.sort { $0.normalizedTime < $1.normalizedTime }
            }
        }
    }

    func removeKeyframe(clipID: UUID, keyframeID: UUID) {
        updateClip(id: clipID) { clip in
            clip.keyframes.removeAll { $0.id == keyframeID }
        }
    }

    func applyKeyframePreset(_ preset: ClipKeyframePreset, to clipID: UUID) {
        updateClip(id: clipID) { clip in
            clip.keyframes = preset.keyframes
        }
        statusMessage = "키프레임 프리셋 '\(preset.title)' 적용 완료"
    }

    func clearKeyframes(for clipID: UUID) {
        updateClip(id: clipID) { clip in
            clip.keyframes = []
        }
        statusMessage = "키프레임을 초기화했습니다."
    }

    // MARK: - 2) 속도 곡선 조작

    func applySpeedCurvePreset(_ preset: SpeedCurvePreset, to clipID: UUID) {
        updateClip(id: clipID) { clip in
            if preset == .none {
                clip.speedCurve = nil
            } else {
                clip.speedCurve = SpeedCurveConfig(preset: preset)
            }
        }
        statusMessage = preset == .none
            ? "속도 곡선을 해제했습니다."
            : "속도 곡선 '\(preset.title)' 적용 완료"
    }

    func updateSpeedCurvePoint(clipID: UUID, pointID: UUID, normalizedPosition: Double, rate: Double) {
        updateClip(id: clipID) { clip in
            var curve = clip.speedCurve ?? SpeedCurveConfig(preset: .custom)
            if let idx = curve.points.firstIndex(where: { $0.id == pointID }) {
                // 양 끝점은 0.0 / 1.0 고정, 중간점은 0.05 ~ 0.95 범위
                if idx == 0 {
                    curve.points[idx].normalizedPosition = 0.0
                } else if idx == curve.points.count - 1 {
                    curve.points[idx].normalizedPosition = 1.0
                } else {
                    curve.points[idx].normalizedPosition = min(0.95, max(0.05, normalizedPosition))
                }
                curve.points[idx].rate = min(4.0, max(0.25, rate))
                curve.points.sort { $0.normalizedPosition < $1.normalizedPosition }
                curve.preset = .custom
                clip.speedCurve = curve
            }
        }
    }

    func addSpeedCurvePoint(clipID: UUID, at normalizedPosition: Double, rate: Double = 1.0) {
        updateClip(id: clipID) { clip in
            var curve = clip.speedCurve ?? SpeedCurveConfig(preset: .custom)
            guard curve.points.count < 8 else { return }
            curve.points.append(SpeedCurvePoint(normalizedPosition: normalizedPosition, rate: rate))
            curve.points.sort { $0.normalizedPosition < $1.normalizedPosition }
            curve.preset = .custom
            clip.speedCurve = curve
        }
    }

    // MARK: - 3) 마스크 · 블렌딩 모드

    func updateClipMask(clipID: UUID, _ mutate: (inout ClipMaskConfig) -> Void) {
        updateClip(id: clipID) { clip in
            var mask = clip.mask ?? ClipMaskConfig()
            mutate(&mask)
            clip.mask = mask.isActive ? mask : nil
        }
    }

    func updateClipBlendMode(clipID: UUID, mode: ClipBlendMode) {
        updateClip(id: clipID) { clip in
            clip.blendMode = mode
        }
    }

    func updateOverlayMaskAndBlend(overlayID: UUID, mask: ClipMaskConfig?, blendMode: ClipBlendMode) {
        mutateProject(rebuildComposition: false) { proj in
            guard let idx = proj.overlayClips.firstIndex(where: { $0.id == overlayID }) else { return }
            proj.overlayClips[idx].mask = (mask?.isActive == true) ? mask : nil
            proj.overlayClips[idx].blendMode = blendMode == .normal ? nil : blendMode
        }
    }

    // MARK: - 4) 역재생 · 프리즈 프레임

    func toggleClipReverse(clipID: UUID) {
        updateClip(id: clipID) { clip in
            clip.isReversed.toggle()
        }
        if let clip = project.clips.first(where: { $0.id == clipID }) {
            statusMessage = clip.isReversed
                ? "'\(clip.displayName)' 역재생 설정 — 미리보기용 역방향 영상을 만드는 중…"
                : "'\(clip.displayName)' 역재생 해제"
            if clip.isReversed { prepareReversedPreview(for: clip) }
        }
    }

    /// 역재생 클립의 미리보기용 역방향 영상(원본 구간만)을 만들어 둡니다. 다 되면 미리보기를 다시 짭니다.
    func prepareReversedPreview(for clip: VideoClipSegment) {
        ReversedPreviewCache.prepareMissing(for: [clip]) { [weak self] ready, error in
            guard let self else { return }
            if let error {
                self.statusMessage = "역재생 미리보기를 만들지 못했습니다(내보내기에는 적용됩니다): \(error.localizedDescription)"
            } else if self.project.clips.contains(where: { $0.isReversed && ReversedPreviewCache.url(for: $0) == ReversedPreviewCache.url(for: ready) }) {
                self.rebuildPreviewComposition(resumeAt: self.currentTime, autoPlay: self.isPlaying)
                self.statusMessage = "'\(ready.displayName)' 역재생 미리보기 준비 완료"
            }
        }
    }

    func reversePreviewStatus(for clip: VideoClipSegment) -> String {
        guard clip.isReversed else { return "켜면 미리보기용 역방향 영상을 만들고, 내보내기에는 FFmpeg reverse·areverse를 씁니다." }
        if clip.trimmedSourceDuration > ReversedPreviewCache.maximumSeconds {
            return "구간이 길어 미리보기는 정방향으로 보입니다. 내보내기에는 역재생이 적용됩니다."
        }
        return FileManager.default.fileExists(atPath: ReversedPreviewCache.url(for: clip).path)
            ? "미리보기도 거꾸로 재생됩니다."
            : "미리보기용 역방향 영상을 만드는 중입니다…"
    }

    /// 현재 플레이헤드 위치의 프레임을 추출해 지정 길이(기본 3초)의 프리즈 프레임 클립을 타임라인에 삽입합니다.
    func insertFreezeFrameAtPlayhead(duration freezeDuration: TimeInterval = 3.0, at requestTime: Double? = nil, shiftsOverlays: Bool = false) {
        let currentTime = requestTime ?? self.currentTime
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, placements: clipPlacements) else {
            statusMessage = "프리즈 프레임을 삽입할 클립 위치로 플레이헤드를 이동하세요."
            return
        }
        let safeDur = min(30.0, max(0.5, freezeDuration))
        let clipIndex = located.placement.clipIndex
        let clip = located.placement.clip
        let splitSourceTime = located.sourceTime

        mutateProject(rebuildComposition: true) { proj in
            guard clipIndex < proj.clips.count else { return }
            let freezeClip = VideoClipSegment(
                sourcePath: clip.sourcePath,
                displayName: "❄️ 프리즈 (\(StorySourceTimeRangeSpec.formatTimecode(splitSourceTime)))",
                sourceDuration: clip.sourceDuration,
                sourceStart: splitSourceTime,
                sourceEnd: min(clip.sourceDuration, splitSourceTime + 0.2),
                playbackRate: 1.0,
                volume: 0.0,
                isMuted: true
            )
            var configuredFreeze = freezeClip
            configuredFreeze.freezeFrame = FreezeFrameConfig(sourceTime: splitSourceTime, duration: safeDur)

            let canSplitBefore = splitSourceTime - clip.sourceStart >= 0.2
            let canSplitAfter = clip.sourceEnd - splitSourceTime >= 0.2

            if canSplitBefore && canSplitAfter {
                var head = clip
                head.sourceEnd = splitSourceTime
                var tail = clip
                tail.id = UUID()
                tail.sourceStart = splitSourceTime
                tail.transitionIn = VideoClipTransition()
                head.keepKeyframes(of: clip)
                tail.keepKeyframes(of: clip)
                proj.clips.replaceSubrange(clipIndex...clipIndex, with: [head, configuredFreeze, tail])
            } else if canSplitBefore {
                proj.clips.insert(configuredFreeze, at: clipIndex + 1)
            } else {
                proj.clips.insert(configuredFreeze, at: clipIndex)
            }
            // 채팅에서는 뒤쪽 자막과 소리가 화면과 어긋나지 않게 함께 밉니다.
            if shiftsOverlays { proj.shiftOverlays(after: currentTime, by: safeDur) }
            selectedClipID = configuredFreeze.id
        }
        statusMessage = "❄️ 현재 프레임에 \(String(format: "%.1f", safeDur))초 프리즈 프레임을 삽입했습니다 (⌘Z 되돌리기)."
    }

    // MARK: - 5) 흔들림 보정

    func updateClipStabilization(clipID: UUID, isEnabled: Bool, strength: StabilizationStrength) {
        updateClip(id: clipID) { clip in
            if isEnabled {
                clip.stabilization = VideoStabilizationConfig(isEnabled: true, strength: strength)
            } else {
                clip.stabilization = nil
            }
        }
        statusMessage = isEnabled
            ? "흔들림 보정(\(strength.title)) 활성화 (내보내기 시 자동 적용)"
            : "흔들림 보정을 해제했습니다."
    }
}
