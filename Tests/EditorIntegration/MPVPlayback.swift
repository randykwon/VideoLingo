import SwiftUI
import VideoLingoCore
@testable import VAutoLang

@main struct MPVPlayback {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        guard MPVLibrary.isAvailable else { print("SKIP libmpv unavailable"); return }
        let app = AppModel(autoloadLastVideo: false)
        let e = app.editor
        defer { e.teardown() }
        let clip = VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: 4)
        e.project = VideoEditProject(clips: [clip])
        e.project.subtitleTracks = [EditableSubtitleTrack(cues: [
            .init(startTime: 0.1, endTime: 1.1, text: "첫 번째 자막"),
            .init(startTime: 1.2, endTime: 3.9, text: "두 번째 자막")
        ])]
        e.duration = 4
        e.previewVolume = 0
        e.setMPVEngineEnabled(true)
        let root = VideoEditorWorkspaceView().environment(app).frame(width: 1280, height: 850)
        let window = NSWindow(contentRect: NSRect(x: 30, y: 40, width: 1280, height: 850),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: root)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .seconds(1))
        guard let engine = e.mpvEngine else { exit(2) }
        for grid in [false, true] {
            e.showsTrackMonitor = grid
            try await Task.sleep(for: .milliseconds(500))
            e.seek(to: 0.2)
            try await Task.sleep(for: .milliseconds(350))
            e.play()
            try await Task.sleep(for: .milliseconds(350))
            let start = engine.renderedFrameCount
            let time = e.currentTime
            let now = Date.now
            try await Task.sleep(for: .milliseconds(1500))
            let count = engine.renderedFrameCount - start
            print("grid", grid, "time", time, e.currentTime, "renders", count, "wall", Date.now.timeIntervalSince(now))
            e.pause()
            guard count >= 45, e.currentTime - time > 1.0 else { exit(3) }
        }
        print("PASS MPVPlayback")
    }
}
