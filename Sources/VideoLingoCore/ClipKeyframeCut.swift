import Foundation

extension ClipKeyframeEvaluator {
    /// 클립의 한 부분(0~1 중 `from`~`to`)만 남길 때, 그 부분의 움직임만 새 클립 기준 시각으로 옮깁니다.
    /// 움직임이 없는 부분이면 빈 배열입니다.
    public static func slice(_ keyframes: [ClipTransformKeyframe], from: Double, to: Double) -> [ClipTransformKeyframe] {
        guard !keyframes.isEmpty, from.isFinite, to.isFinite, to - from > 1e-9 else { return keyframes }
        guard from > 1e-9 || to < 1 - 1e-9 else { return keyframes }
        let sorted = keyframes.sorted { $0.normalizedTime < $1.normalizedTime }

        func key(at time: Double) -> ClipTransformKeyframe {
            let v = evaluate(keyframes: sorted, at: time)
            return ClipTransformKeyframe(normalizedTime: (time - from) / (to - from), scale: v.scale, offsetX: v.offsetX, offsetY: v.offsetY,
                                         rotationDegrees: v.rotationDegrees, opacity: v.opacity, easing: .linear)
        }
        /// 완급이 있는 구간의 중간에서 잘리면 곡선 모양이 달라지지 않게 잘게 나눈 직선으로 잇습니다.
        func partial(_ a: Double, _ b: Double, easing: KeyframeEasing) -> [ClipTransformKeyframe] {
            guard easing != .linear, b - a > 1e-9 else { return [key(at: b)] }
            return (1...8).map { key(at: a + (b - a) * Double($0) / 8) }
        }

        let inside = sorted.filter { $0.normalizedTime > from && $0.normalizedTime < to }
        let next = sorted.first { $0.normalizedTime >= to }
        var result = [key(at: from)]
        if let first = inside.first {
            // 첫 키프레임 앞은 값이 그대로이므로 이을 곡선이 없습니다.
            let isCut = sorted[0].normalizedTime < from
            result += isCut ? partial(from, first.normalizedTime, easing: first.easing) : [key(at: first.normalizedTime)]
            for item in inside.dropFirst() {
                var moved = item
                moved.normalizedTime = min(1, max(0, (item.normalizedTime - from) / (to - from)))
                result.append(moved)
            }
            result += partial(inside[inside.count - 1].normalizedTime, to, easing: next?.easing ?? .linear)
        } else {
            let isCut = sorted[0].normalizedTime < from
            result += partial(from, to, easing: isCut ? next?.easing ?? .linear : .linear)
        }
        let still = result.allSatisfy { k in
            abs(k.scale - 1) < 1e-6 && abs(k.offsetX) < 1e-6 && abs(k.offsetY) < 1e-6 && abs(k.rotationDegrees) < 1e-6 && abs(k.opacity - 1) < 1e-6
        }
        return still ? [] : result
    }
}

extension VideoClipSegment {
    /// `original`에서 지금의 원본 구간만 잘라낸 클립에, 그 구간의 키프레임만 남깁니다.
    public mutating func keepKeyframes(of original: VideoClipSegment) {
        guard !original.keyframes.isEmpty, original.freezeFrame == nil, original.trimmedSourceDuration > 0 else { return }
        let length = original.trimmedSourceDuration
        let a = (sourceStart - original.sourceStart) / length, b = (sourceEnd - original.sourceStart) / length
        // 역재생은 원본의 끝부터 보여 줍니다.
        keyframes = original.isReversed
            ? ClipKeyframeEvaluator.slice(original.keyframes, from: 1 - b, to: 1 - a)
            : ClipKeyframeEvaluator.slice(original.keyframes, from: a, to: b)
    }
}

public enum FFmpegErrorText {
    /// FFmpeg은 수식이 틀리면 수식 전체를 여러 번 찍어 수백만 자가 되기도 합니다. 처음과 끝의 몇 줄만 짧게 남깁니다.
    public static func brief(_ text: String, lines limit: Int = 6, width: Int = 200) -> String {
        var seen = Set<String>()
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.count > width ? String($0.prefix(width)) + "…" : String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && seen.insert($0).inserted }
        guard lines.count > limit else { return lines.joined(separator: "\n") }
        return (lines.prefix(limit / 2) + ["…"] + lines.suffix(limit - limit / 2)).joined(separator: "\n")
    }
}
