import Foundation

// MARK: - 여러 영상 오디오 믹서
// V1과 V2 이상 영상 트랙을 트랙 단위로 섞습니다(볼륨·음소거·솔로·프리셋).
// 바뀐 값은 클립의 volume·isMuted에 그대로 들어가 미리보기와 내보내기에 함께 반영됩니다.
// 소리를 떼어 낸 클립(detachedAudioID)과 이미지는 건드리지 않습니다.

public enum VideoAudioChannel: Hashable, Sendable {
    case v1
    case lane(UUID)
}

public struct VideoAudioChannelState: Identifiable, Equatable, Sendable {
    public var id: VideoAudioChannel { channel }
    public var channel: VideoAudioChannel
    /// V1, V2, V3…
    public var name: String
    /// 소리를 낼 수 있는 클립 수.
    public var clipCount: Int
    /// 소리를 내는 클립들의 평균 볼륨(0~2).
    public var volume: Double
    /// 모든 클립이 음소거면 true.
    public var isMuted: Bool
}

public enum VideoAudioMixPreset: String, CaseIterable, Identifiable, Sendable {
    case equal, mainFirst, overlaysFirst, overlaysOn

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .equal: "모든 영상 같은 크기"
        case .mainFirst: "V1 위주 (나머지 35%)"
        case .overlaysFirst: "V2 이상 위주 (V1 35%)"
        case .overlaysOn: "V2 이상 소리 모두 켜기"
        }
    }
}

public enum VideoAudioMixer {

    /// 소리를 낼 수 있는 트랙 목록(V1 + 소리 있는 V2 이상).
    public static func channels(_ project: VideoEditProject) -> [VideoAudioChannelState] {
        var out: [VideoAudioChannelState] = []
        let main = project.clips.filter { $0.detachedAudioID == nil }
        if !main.isEmpty {
            out.append(.init(channel: .v1, name: "V1", clipCount: main.count,
                             volume: average(main.map(\.volume)), isMuted: main.allSatisfy(\.isMuted)))
        }
        for (index, lane) in project.videoLanes.enumerated() {
            let items = lane.items.filter(hasAudio)
            guard !items.isEmpty else { continue }
            out.append(.init(channel: .lane(lane.id), name: "V\(index + 2)", clipCount: items.count,
                             volume: average(items.map(\.volume)), isMuted: items.allSatisfy(\.isMuted)))
        }
        return out
    }

    public static func setVolume(_ volume: Double, for channel: VideoAudioChannel, in project: VideoEditProject) -> VideoEditProject {
        let v = min(2, max(0, volume))
        return edit(channel, in: project, main: { $0.volume = v }, overlay: { $0.volume = v })
    }

    /// 음소거를 켜고 끕니다. 끌 때 볼륨이 0이면 100%로 되살립니다.
    public static func setMuted(_ muted: Bool, for channel: VideoAudioChannel, in project: VideoEditProject) -> VideoEditProject {
        edit(channel, in: project,
             main: { $0.isMuted = muted; if !muted && $0.volume == 0 { $0.volume = 1 } },
             overlay: { $0.isMuted = muted; if !muted && $0.volume == 0 { $0.volume = 1 } })
    }

    /// 이 트랙 소리만 남기고 다른 영상 트랙은 음소거합니다.
    public static func solo(_ channel: VideoAudioChannel, in project: VideoEditProject) -> VideoEditProject {
        var next = project
        for other in channels(project).map(\.channel) where other != channel {
            next = setMuted(true, for: other, in: next)
        }
        return setMuted(false, for: channel, in: next)
    }

    /// 지금 혼자 소리를 내는 트랙(다른 트랙이 모두 음소거일 때).
    public static func soloedChannel(_ project: VideoEditProject) -> VideoAudioChannel? {
        let list = channels(project)
        let audible = list.filter { !$0.isMuted }
        guard list.count > 1, audible.count == 1 else { return nil }
        return audible[0].channel
    }

    public static func apply(_ preset: VideoAudioMixPreset, to project: VideoEditProject) -> VideoEditProject {
        var next = project
        for state in channels(project) {
            let isMain = state.channel == .v1
            switch preset {
            case .equal:
                next = setMuted(false, for: state.channel, in: next)
                next = setVolume(1, for: state.channel, in: next)
            case .mainFirst:
                next = setMuted(false, for: state.channel, in: next)
                next = setVolume(isMain ? 1 : 0.35, for: state.channel, in: next)
            case .overlaysFirst:
                next = setMuted(false, for: state.channel, in: next)
                next = setVolume(isMain ? 0.35 : 1, for: state.channel, in: next)
            case .overlaysOn:
                if !isMain { next = setMuted(false, for: state.channel, in: next) }
            }
        }
        return next
    }

    // MARK: - 내부

    static func hasAudio(_ layer: VideoOverlayClip) -> Bool { !layer.isImage && layer.detachedAudioID == nil }

    static func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func edit(_ channel: VideoAudioChannel, in project: VideoEditProject,
                     main: (inout VideoClipSegment) -> Void, overlay: (inout VideoOverlayClip) -> Void) -> VideoEditProject {
        var next = project
        switch channel {
        case .v1:
            for i in next.clips.indices where next.clips[i].detachedAudioID == nil { main(&next.clips[i]) }
        case .lane(let lane):
            for i in next.overlayClips.indices where next.overlayClips[i].lane == lane && hasAudio(next.overlayClips[i]) {
                overlay(&next.overlayClips[i])
            }
        }
        return next
    }
}
