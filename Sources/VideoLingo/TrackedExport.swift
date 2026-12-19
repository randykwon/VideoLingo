import CoreImage
import SwiftUI
import VideoLingoCore

struct TrackedBadge: View {
    let item: MotionTrackedAttachment
    var body: some View {
        Group {
            switch item.kind {
            case .text:
                Text(item.text)
                    .font(.system(size: max(14, item.fontSize), weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.yellow.opacity(0.8), lineWidth: 1.5))
            case .sticker:
                Text(item.stickerEmoji)
                    .font(.system(size: 42))
                    .shadow(radius: 4)
            case .image:
                if let path = item.imagePath, let nsImg = NSImage(contentsOfFile: path) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 84, height: 84)
                }
            }
        }
    }
}

enum TrackedExport {
    @MainActor static func render(_ item: MotionTrackedAttachment, to url: URL, height: Int) throws {
        let renderer = ImageRenderer(content: TrackedBadge(item: item).fixedSize().padding(5))
        renderer.scale = CGFloat(height) / 720
        guard let cg = renderer.cgImage,
            let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileReadCorruptFile) }
        try data.write(to: url)
    }

    static func filters(_ item: MotionTrackedAttachment, index: Int, base: String, output: String) -> [String] {
        // A balanced expression keeps evaluation logarithmic even with long tracking runs.
        let points = item.points
        func curve(_ key: KeyPath<MotionTrackPoint, Double>) -> String {
            guard let first = points.first else { return "0" }
            if points.allSatisfy({ $0[keyPath: key] == first[keyPath: key] }) { return String(first[keyPath: key]) }
            func branch(_ l: Int, _ r: Int) -> String {
                if r - l > 1 {
                    let m = (l + r) / 2
                    return "if(lt(t,\(points[m].time)),\(branch(l,m)),\(branch(m,r)))"
                }
                let a = points[l]
                let b = points[r]
                let start = a[keyPath: key]
                return "(\(start)+(\(b[keyPath:key]-start))*clip((t-\(a.time))/\(max(0.00001,b.time-a.time)),0,1))"
            }
            return branch(0, points.count - 1)
        }
        let enable = points.isEmpty ? "0" : "between(t,\(item.startTime),\(item.endTime))"
        return [
            "[\(index):v]format=rgba,setpts=PTS+\(item.startTime)/TB,scale=w='max(2,iw*\(curve(\.scale)))':h=-1:eval=frame[\(output)img]",
            "[\(base)][\(output)img]overlay=x='W*\(curve(\.x))-w/2':y='H*\(curve(\.y))-h/2':enable='\(enable)':eval=frame[\(output)]",
        ]
    }
}

extension TrackedExport {
    static func supportsASS(_ ffmpeg: URL) throws -> Bool {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = ffmpeg
        p.arguments = ["-hide_banner", "-filters"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains {
            $0.split(separator: " ").dropFirst().first == "ass"
        }
    }

    // Minimal FFmpeg builds omit libass. Reuse the native subtitle compositor and
    // encode only changes in the overlay, with explicit blank frames between cues.
    static func subtitleSequence(_ project: VideoEditProject, width: Int, height: Int, directory: URL) throws -> URL {
        let duration = project.totalDuration
        var times: Set<Double> = [0, duration]
        for track in project.subtitleTracks where track.isVisible {
            for cue in track.cues {
                let start = max(0, cue.startTime)
                let end = min(duration, cue.endTime)
                guard end > start else { continue }
                times.insert(start)
                times.insert(end)
                if cue.styled(track.style).animation != .none {
                    times.formUnion(stride(from: start, to: end, by: 1.0 / 30))
                }
            }
        }
        let compositor = SubtitleBurnInCompositor(
            tracks: project.subtitleTracks, renderSize: CGSize(width: width, height: height))
        let context = CIContext(options: [.cacheIntermediates: false])
        let clear = CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let ordered = times.sorted()
        var manifest = "ffconcat version 1.0\n"
        for (i, t) in ordered.enumerated() {
            try Task.checkCancellation()
            let end = i + 1 < ordered.count ? ordered[i + 1] : t
            let overlay = t < duration ? compositor.overlayImage(at: (t + end) / 2) : nil
            let name = overlay == nil ? "blank.png" : "cue\(i).png"
            let url = directory.appending(path: name)
            if !FileManager.default.fileExists(atPath: url.path) {
                try autoreleasepool {
                    try context.writePNGRepresentation(
                        of: overlay ?? clear, to: url, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                }
            }
            manifest += "file \(name)\noption framerate 1000\n"
            if end > t { manifest += "duration \(end-t)\n" }
        }
        let url = directory.appending(path: "captions.ffconcat")
        try manifest.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
