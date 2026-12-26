import SwiftUI
import VideoLingoCore
@testable import VAutoLang

/// 얼굴로 영상 찾기: 화면에서 얼굴 지정 → 타임라인과 미디어 빈의 영상별 결과.
/// 그린 얼굴로 돌립니다. FACE_A·FACE_B(사람마다 사진 한 장)를 주면 그 사진으로 영상을 만듭니다.
@main struct FaceFinderCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let env = ProcessInfo.processInfo.environment
        let folder = URL.temporaryDirectory.appending(path: "FaceFinder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func check(_ value: Bool, _ text: String) {
            print(value ? "ok  " : "FAIL", text)
            if !value { exit(1) }
        }
        func photo(_ name: String, _ given: String?, _ draw: () -> NSImage) throws -> URL {
            if let given { return URL(filePath: given) }
            let url = folder.appending(path: name)
            let bitmap = NSBitmapImageRep(data: draw().tiffRepresentation!)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: url)
            return url
        }
        let a = try photo("a.png", env["FACE_A"]) { drawFace(.init(red: 0.93, green: 0.76, blue: 0.64, alpha: 1), hair: .brown, wide: 1, long: false) }
        let b = try photo("b.png", env["FACE_B"]) { drawFace(.init(red: 0.72, green: 0.52, blue: 0.40, alpha: 1), hair: .black, wide: 1.25, long: true) }
        let blank = try photo("blank.png", nil) { NSImage(size: .init(width: 640, height: 640), flipped: false) { NSColor.darkGray.setFill(); $0.fill(); return true } }

        /// 사진을 순서대로 4초씩 보여 주는 영상.
        func video(_ name: String, _ photos: [URL]) throws -> String {
            let out = folder.appending(path: name).path
            var args = ["-v", "error", "-y"]
            for p in photos { args += ["-loop", "1", "-t", "4", "-r", "10", "-i", p.path] }
            let fit = photos.indices.map { "[\($0):v]scale=640:640:force_original_aspect_ratio=decrease,pad=640:640:-1:-1,setsar=1[v\($0)]" }
            args += ["-filter_complex", (fit + [photos.indices.map { "[v\($0)]" }.joined() + "concat=n=\(photos.count):v=1:a=0,format=yuv420p[o]"]).joined(separator: ";"),
                     "-map", "[o]", "-c:v", "libx264", "-preset", "ultrafast", out]
            let process = Process()
            process.executableURL = FFmpegToolLocator.executable(named: "ffmpeg")
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            check(process.terminationStatus == 0, "영상 만들기 \(name)")
            return out
        }
        let mixed = try video("mixed.mp4", [a, blank, b, a]), other = try video("other.mp4", [b, blank]), bin = try video("bin.mp4", [blank, a])

        let app = AppModel(autoloadLastVideo: false)
        let editor = app.editor
        defer { editor.teardown() }
        var project = VideoEditProject(clips: [
            VideoClipSegment(sourcePath: other, sourceDuration: 8),
            VideoClipSegment(sourcePath: mixed, sourceDuration: 16, sourceStart: 0, sourceEnd: 8),
            VideoClipSegment(sourcePath: mixed, sourceDuration: 16, sourceStart: 8, sourceEnd: 16)
        ])
        project.mediaBin = [MediaBinAsset(sourcePath: bin, duration: 8)]
        editor.project = project
        editor.duration = project.totalDuration
        let finder = editor.faceFinder
        func wait() async throws {
            for _ in 0..<1200 where finder.running { try await Task.sleep(for: .milliseconds(50)) }
            check(!finder.running, "끝남")
        }

        editor.currentTime = 6
        finder.pickFromPreview(editor)
        try await wait()
        check(finder.error?.hasPrefix("이 화면에서") == true && finder.target.isEmpty, "얼굴 없는 화면은 안내만 함")

        let backend = await PersonRecognitionService.shared.activeBackendName()
        let refA = try await PersonRecognitionService.shared.references(.file(a)), refB = try await PersonRecognitionService.shared.references(.file(b))
        print("     \(backend) · A↔B 거리", PersonStoryEngine.cosineDistance(refA[0].sample.embedding, refB[0].sample.embedding),
              "· 기준", FaceFinderModel.baseDistance(backend))

        editor.currentTime = 9
        finder.pickFromPreview(editor)
        try await wait()
        for v in finder.videos { print("     #\(v.index)", v.source.name, v.segments.map { "\($0.start)~\($0.end) d=\($0.distance)" }) }
        check(finder.error == nil && finder.searched == 3, "영상 3개를 살펴봄")
        // 같은 틀로 그린 얼굴은 서로 가까워 엄격하게 봅니다. 조절하면 다시 읽지 않고 바로 골라집니다.
        if env["FACE_A"] == nil { finder.tolerance = 0.6 }
        check(finder.videos.map(\.source.path) == [mixed, bin] && finder.videos.map(\.index) == [2, 3], "A는 2번과 3번 영상에만 나옴")
        check(finder.videos[0].segments.count == 2 && abs(finder.videos[0].segments[1].start - 12) < 1, "한 영상 안에서 두 곳")
        let placed = FaceFinder.placements(of: finder.videos[0].segments, path: mixed, in: editor.project)
        check(placed.map(\.clip) == [2, 3] && abs(placed[1].start - 20) < 1, "타임라인 클립 번호와 시각")
        check(editor.recognizedPeople.isEmpty && editor.project == project, "인물 목록과 타임라인은 그대로")

        if let path = env["SNAPSHOT"] {
            let view = FaceFinderSection(editor: editor).frame(width: 320).padding(12).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            try await Task.sleep(for: .milliseconds(400))
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: path))
        }

        let started = Date.now
        finder.pickPhoto(b, editor)
        try await wait()
        check(finder.videos.map(\.source.path) == [other, mixed], "B는 사진으로 찾음")
        check(Date.now.timeIntervalSince(started) < 2, "이미 살펴본 영상은 다시 읽지 않음")

        finder.includeMediaBin = false
        finder.pickPhoto(a, editor)
        try await wait()
        check(finder.searched == 2 && finder.videos.map(\.source.path) == [mixed], "미디어 빈을 빼고 찾기")
        finder.includeMediaBin = true
        finder.searchAgain(editor)
        try await wait()
        let extra = finder.videos.first { $0.source.path == bin }!
        finder.append(extra.segments[0], of: extra, to: editor)
        check(editor.project.clips.count == 4 && editor.project.clips[3].sourcePath == bin && abs(editor.project.clips[3].sourceStart - 4) < 1,
              "타임라인에 없는 장면을 V1 끝에 추가")
        finder.searchAgain(editor)
        finder.cancel()
        check(!finder.running, "중지")
        editor.project = VideoEditProject()
        check(finder.target.isEmpty && finder.videos.isEmpty, "다른 프로젝트를 열면 비움")
        print("PASS FaceFinder")
    }

    @MainActor static func drawFace(_ skin: NSColor, hair: NSColor, wide: CGFloat, long: Bool) -> NSImage {
        NSImage(size: .init(width: 640, height: 640), flipped: false) { rect in
            NSColor(white: 0.75, alpha: 1).setFill(); rect.fill()
            func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: NSColor) {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 320 + x * wide - w * wide / 2, y: y - h / 2, width: w * wide, height: h)).fill()
            }
            let shade = skin.blended(withFraction: 0.35, of: .black)!
            if long { oval(0, 330, 330, 460, hair) }
            oval(0, 120, 120, 200, shade)
            oval(0, 430, 280, 230, hair)
            NSGradient(starting: skin, ending: shade)!.draw(in: NSBezierPath(ovalIn: NSRect(x: 320 - 120 * wide, y: 160, width: 240 * wide, height: 320)),
                                                            relativeCenterPosition: .init(x: 0, y: 0.1))
            for side in [-1.0, 1.0] as [CGFloat] {
                oval(side * 52, 345, 56, 26, .white)
                oval(side * 52, 345, 24, 24, .init(red: 0.25, green: 0.15, blue: 0.1, alpha: 1))
                oval(side * 52, 345, 10, 10, .black)
                oval(side * 52, 378, 66, 10, hair)
                oval(side * 12, 272, 12, 8, shade.blended(withFraction: 0.5, of: .black)!)
            }
            oval(0, 285, 36, 30, shade.withAlphaComponent(0.5))
            oval(0, 225, 86, 24, .init(red: 0.7, green: 0.25, blue: 0.25, alpha: 1))
            oval(0, 226, 76, 4, .init(red: 0.3, green: 0.08, blue: 0.08, alpha: 1))
            return true
        }
    }
}
