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
                    .font(.system(size: max(28, 42)))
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
            if points.allSatisfy({ $0[keyPath:key] == first[keyPath:key] }) { return String(first[keyPath:key]) }
            func branch(_ l: Int, _ r: Int) -> String {
                if r - l > 1 {
                    let m = (l + r) / 2
                    return "if(lt(t,\(points[m].time)),\(branch(l,m)),\(branch(m,r)))"
                }
                let a = points[l], b = points[r], start = a[keyPath:key]
                return "(\(start)+(\(b[keyPath:key]-start))*clip((t-\(a.time))/\(max(0.00001,b.time-a.time)),0,1))"
            }
            return branch(0, points.count-1)
        }
        let enable = points.isEmpty ? "0" : "between(t,\(item.startTime),\(item.endTime))"
        return [
            "[\(index):v]format=rgba,scale=w='max(2,iw*\(curve(\.scale)))':h=-1:eval=frame[\(output)img]",
            "[\(base)][\(output)img]overlay=x='W*\(curve(\.x))-w/2':y='H*\(curve(\.y))-h/2':enable='\(enable)':eval=frame[\(output)]"
        ]
    }
}
