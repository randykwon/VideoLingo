import Foundation
import Testing
@testable import VideoLingoCore

private func mixProject() -> (VideoEditProject, UUID, UUID) {
    let laneA = UUID(), laneB = UUID()
    var a = VideoOverlayClip(sourcePath: "/tmp/b.mp4", displayName: "b", sourceDuration: 20, sourceStart: 0, sourceEnd: 10,
                             timelineStart: 0, layout: .fullCutaway, cornerRadius: 0, isMuted: true)
    a.laneID = laneA
    var b = VideoOverlayClip(sourcePath: "/tmp/c.mp4", displayName: "c", sourceDuration: 20, sourceStart: 0, sourceEnd: 10,
                             timelineStart: 2, layout: .fullCutaway, cornerRadius: 0, isMuted: true)
    b.laneID = laneB
    b.volume = 0
    var p = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 30, sourceStart: 0, sourceEnd: 30)])
    p.overlayClips = [a, b]
    return (p, laneA, laneB)
}

@Test func videoAudioMixerListsTracksAndAppliesPresets() {
    let (p, laneA, laneB) = mixProject()
    let list = VideoAudioMixer.channels(p)
    #expect(list.map(\.name) == ["V1", "V2", "V3"])
    #expect(list[1].isMuted && list[2].isMuted)

    let on = VideoAudioMixer.apply(.overlaysOn, to: p)
    #expect(VideoAudioMixer.channels(on).allSatisfy { !$0.isMuted })
    // 볼륨 0이던 트랙은 켤 때 100%로 되살립니다.
    #expect(on.overlayClips.first { $0.lane == laneB }?.volume == 1)

    let main = VideoAudioMixer.apply(.mainFirst, to: p)
    #expect(main.clips[0].volume == 1)
    #expect(main.overlayClips.allSatisfy { $0.volume == 0.35 && !$0.isMuted })

    let solo = VideoAudioMixer.solo(.lane(laneA), in: on)
    #expect(VideoAudioMixer.soloedChannel(solo) == .lane(laneA))
    #expect(solo.clips[0].isMuted)
    #expect(VideoAudioMixer.soloedChannel(on) == nil)

    let louder = VideoAudioMixer.setVolume(1.5, for: .lane(laneA), in: on)
    #expect(louder.overlayClips.first { $0.lane == laneA }?.volume == 1.5)
    #expect(louder.overlayClips.first { $0.lane == laneB }?.volume == 1)
}
