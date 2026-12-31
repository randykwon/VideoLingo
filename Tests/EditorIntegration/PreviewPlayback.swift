import SwiftUI
import AVFoundation
import VideoLingoCore
@testable import VAutoLang

@main struct PreviewPlayback {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let app = AppModel(autoloadLastVideo: false)
        let editor = app.editor
        defer { editor.teardown() }
        let root = VideoEditorWorkspaceView().environment(app).frame(width: 1450, height: 1030)
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 1450, height: 1030),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        // 원본을 그대로 트는 길은 편집본 길이가 파일 길이와 같을 때만 쓰입니다. 진짜 영상 샘플은 길이가 딱 떨어지지 않습니다.
        let length = try await AVURLAsset(url: URL(filePath: CommandLine.arguments[1])).load(.duration).seconds
        let clip = VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: length)
        let base = VideoEditProject(clips: [clip])
        func check(_ project: VideoEditProject, direct: Bool) async throws {
            editor.project = project
            editor.duration = project.totalDuration
            editor.currentTime = 0
            editor.setMPVEngineEnabled(false)
            for _ in 0..<500 where editor.isBuildingPreview {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard !editor.isBuildingPreview, let item = editor.player.currentItem,
                  (item.asset is AVURLAsset) == direct else { exit(2) }
            if direct {
                guard item.audioMix == nil, item.videoComposition == nil else { exit(3) }
            } else {
                guard item.videoComposition?.renderSize == CGSize(width: 1280, height: 720) else { exit(4) }
            }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            editor.player.isMuted = true
            editor.play()
            let frames = try await FrameProbe(output: output).countFrames()
            let position = editor.player.currentTime().seconds
            editor.pause()
            item.remove(output)
            print("direct", direct, "time", editor.player.currentTime().seconds, "frames", frames, item.error as Any)
            guard position >= 1.49, frames >= 30 else { exit(5) }
        }
        try await check(base, direct: true)
        var modified = base
        modified.clips[0].keyframes = ClipKeyframePreset.slowZoomIn.keyframes
        try await check(modified, direct: false)
        let export = try await VideoEditCompositionBuilder.build(project: modified)
        let result = VideoEditCompositionBuilder.makeVideoComposition(for: export, project: modified, burnInSubtitles: false)
        guard result?.renderSize == CGSize(width: 1920, height: 1080) else { exit(6) }
        for change in 0..<4 {
            var p = base
            switch change {
            case 0: p.clips[0].volume = 0.5
            case 1: p.clips[0].sourceStart = 1
            case 2: p.clips[0].playbackRate = 2
            default: p.clips[0].isMuted = true
            }
            let built = try await VideoEditCompositionBuilder.build(project: p, useProxies: true)
            guard built.directPreviewAsset == nil else { exit(7) }
        }
        var layered = base
        let overlay = VideoOverlayClip(sourcePath: clip.sourcePath, displayName: "V2", sourceDuration: length,
                                       sourceStart: 2, sourceEnd: 3.5, timelineStart: 1,
                                       layout: .fullCutaway, cornerRadius: 0, isMuted: true, layerOrder: 0)
        layered.overlayClips = [overlay]
        try await check(layered, direct: true)
        guard let player = editor.overlayPlayers[overlay.id],
              abs(player.currentTime().seconds - 2.5) < 0.25, player.timeControlStatus == .paused else { exit(8) }
        print("PASS PreviewPlayback")
    }
}

// Only one consumer reads this output, between attachment and removal on the main actor.
// Sample independently of SwiftUI layout so busy UI ticks don't look like decoder drops.
private struct FrameProbe: @unchecked Sendable {
    let output: AVPlayerItemVideoOutput

    @concurrent func countFrames() async throws -> Int {
        var count = 0
        let start = CACurrentMediaTime()
        while CACurrentMediaTime() - start < 6 {
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: time),
               output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil {
                count += 1
            }
            if time.seconds >= 1.5 { break }
            try await Task.sleep(for: .milliseconds(3))
        }
        return count
    }
}
