import AVFoundation
import SwiftUI
import VideoLingoCore

enum GraphicPaint {
    static func image(_ layers: [GraphicLayer], size: CGSize, t: Double) -> CGImage? {
        let w = size.width
        let h = size.height
        guard w > 1, h > 1,
            let c = CGContext(
                data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        c.translateBy(x: 0, y: h)
        c.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
        for g in layers where g.active(t) {
            c.saveGState()
            defer { c.restoreGState() }
            let center = g.center(t)
            let elapsed = t - g.start
            let u = min(w, h) * 0.08 * g.scale * center.scale
            let rgb = Int(g.ink.hex.dropFirst(), radix: 16) ?? 0xffffff
            let ink = NSColor(
                srgbRed: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255,
                alpha: 1)
            c.setAlpha(g.opacity)
            c.setStrokeColor(ink.cgColor)
            c.setFillColor(ink.cgColor)
            c.setLineWidth(u * 0.11)
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.translateBy(x: center.x * w, y: center.y * h)
            c.rotate(by: g.angle * .pi / 180)
            func line(_ pts: [CGPoint], fill: Bool = false) {
                c.beginPath()
                c.addLines(between: pts)
                if fill {
                    c.closePath()
                    c.fillPath()
                } else {
                    c.strokePath()
                }
            }
            func rect(_ x: Double, _ y: Double, _ a: Double, _ b: Double, _ color: NSColor, _ radius: Double = 0) {
                c.setFillColor(color.cgColor)
                c.addPath(
                    CGPath(
                        roundedRect: CGRect(x: x, y: y, width: a, height: b), cornerWidth: radius, cornerHeight: radius,
                        transform: nil))
                c.fillPath()
            }
            let hole = CGRect(x: -u * 1.65, y: -u * 1.65, width: u * 3.3, height: u * 3.3)
            switch g.kind {
            case .adjust, .mono, .blur, .person: continue
            case .arrow:
                line([.init(x: -2 * u, y: u), .init(x: 2 * u, y: -u)])
                line(
                    [.init(x: 0.75 * u, y: -1.1 * u), .init(x: 2 * u, y: -u), .init(x: 1.35 * u, y: 0.05 * u)],
                    fill: true)
            case .pen:
                line(g.path.map { CGPoint(x: ($0.x - 0.5) * w * g.scale, y: ($0.y - 0.5) * h * g.scale) })
            case .box: c.stroke(CGRect(x: -2 * u, y: -u, width: u * 4, height: u * 2))
            case .circle, .lens, .spot:
                if g.kind == .spot {
                    let l = 2 * (w + h)
                    c.addRect(CGRect(x: -l, y: -l, width: l * 2, height: l * 2))
                    c.addEllipse(in: hole)
                    c.setFillColor(NSColor.black.withAlphaComponent(0.64).cgColor)
                    c.fillPath(using: .evenOdd)
                }
                c.strokeEllipse(in: hole)
            case .particles:
                for i in 0..<55 {
                    let k = Double(i)
                    let x = (k * 0.61803).truncatingRemainder(dividingBy: 1) - 0.5
                    let y =
                        (k * 0.41421 + elapsed * (0.28 + 0.05 * Double(i % 5))).truncatingRemainder(dividingBy: 1) - 0.5
                    c.saveGState()
                    c.translateBy(x: x * w + sin(elapsed * 4 + k) * u, y: y * h)
                    c.rotate(by: k + elapsed * 3)
                    rect(-u * 0.055, -u * 0.12, u * 0.11, u * 0.24, i % 3 == 0 ? .white : ink)
                    c.restoreGState()
                }
            case .pulse:
                guard let beat = g.beats.last(where: { $0 <= elapsed }), elapsed - beat < 0.38 else { continue }
                let phase = (elapsed - beat) / 0.38
                c.setAlpha(g.opacity * (1 - phase))
                c.setLineWidth(u * 0.23 * (1 - phase))
                c.strokeEllipse(in: hole.insetBy(dx: -phase * u * 3, dy: -phase * u * 3))
            case .gauge, .bars, .count, .place:
                PicturePaint.draw(g, in: c, unit: u, elapsed: elapsed, ink: ink)
            default:
                if g.kind == .pop {
                    let bounce = 1 + sin(min(1, elapsed / 0.32) * .pi) * 0.27
                    c.scaleBy(x: bounce, y: bounce)
                    c.rotate(by: -0.06)
                }
                if g.kind == .callout {
                    c.fillEllipse(in: CGRect(x: -u * 0.14, y: -u * 0.14, width: u * 0.28, height: u * 0.28))
                    let dir = center.x < 0.5 ? 1.0 : -1.0
                    line([.zero, .init(x: u * dir, y: -u * 1.6), .init(x: 2 * u * dir, y: -u * 1.6)])
                    c.translateBy(x: 2 * u * dir, y: -u * 2.15)
                }
                let fg: NSColor = [.bubble, .news, .ticker, .lower, .callout].contains(g.kind) ? .white : ink
                let font = NSFont.systemFont(ofSize: u * (g.kind == .pop ? 1.22 : 0.87), weight: .heavy)
                let label = NSAttributedString(string: g.text, attributes: [.font: font, .foregroundColor: fg])
                let width = label.size().width
                let factor = g.kind == .ticker ? 1 : min(1, w * 0.86 / max(1, width))
                c.scaleBy(x: factor, y: factor)
                let a = width / 2 + u * 0.36
                let dark = NSColor(srgbRed: 0.04, green: 0.06, blue: 0.12, alpha: 0.91)
                switch g.kind {
                case .ticker:
                    rect(-w, -u * 0.74, w * 2, u * 1.48, dark)
                    rect(-w, u * 0.66, w * 2, u * 0.08, ink)
                    c.translateBy(x: (w + width) * (0.5 - elapsed / g.duration), y: 0)
                case .news, .lower:
                    let slide = max(0, 1 - elapsed * 4)
                    c.translateBy(x: -w * slide * slide, y: 0)
                    let half = g.kind == .news ? w / factor : a
                    rect(-half, -u * 0.72, half * 2, u * 1.44, dark)
                    rect(-half, u * 0.65, half * 2, u * 0.09, ink)
                    rect(-a, -u * 0.72, u * 0.13, u * 1.44, ink)
                case .bubble, .callout:
                    rect(-a, -u * 0.78, 2 * a, 1.56 * u, dark, u * 0.32)
                    rect(-a + u * 0.12, -u * 0.49, u * 0.08, u * 0.98, ink)
                    if g.kind == .bubble {
                        c.setFillColor(dark.cgColor)
                        line(
                            [
                                .init(x: -u * 0.35, y: u * 0.74), .init(x: u * 0.15, y: u * 0.74),
                                .init(x: -u * 0.24, y: u * 1.14),
                            ], fill: true)
                    }
                default:
                    c.setShadow(offset: .init(width: 0, height: -u * 0.05), blur: u * 0.1, color: NSColor.black.cgColor)
                    if g.kind == .pop {
                        NSAttributedString(
                            string: g.text, attributes: [.font: font, .strokeWidth: 10, .strokeColor: NSColor.black]
                        ).draw(at: .init(x: -width / 2, y: -label.size().height / 2))
                    }
                }
                label.draw(at: .init(x: -width / 2, y: -label.size().height / 2))
            }
        }
        return c.makeImage()
    }
}

private struct GraphicBitmap: View, Equatable {
    let layers: [GraphicLayer]
    let size: CGSize
    let time: Double
    var body: some View {
        if let image = GraphicPaint.image(layers, size: size, t: time) {
            Image(decorative: image, scale: 1).resizable()
        }
    }
}

struct GraphicCanvas: View {
    @State private var sourceRatio: Double?

    let editor: VideoEditorModel
    @State private var draft: GraphicLayer?
    @State private var stroke: [MotionTrackPoint] = []
    var body: some View {
        let editing = editor.desk == .graphics
        let t = editing || !editor.project.graphicLayers.isEmpty ? editor.currentTime : 0
        let visible = editor.project.graphicLayers.filter { $0.active(t) }.map { $0.id == draft?.id ? draft ?? $0 : $0 }
        if editing || !visible.isEmpty {
            let path = editor.project.clips.first?.sourcePath
            let display = editor.player.currentItem?.presentationSize ?? .zero
            let ratio =
                editor.project.aspectPreset.targetAspectRatio
                ?? (display.height > 0 ? display.width / display.height : sourceRatio)
            GeometryReader { proxy in
                let size = proxy.size
                let factor = min(2, 1280 / max(1, size.width))
                let pixel = CGSize(width: size.width * factor, height: size.height * factor)
                ZStack {
                    if !visible.isEmpty {
                        let animated = visible.contains {
                            !$0.tracking.isEmpty
                                || [.particles, .pulse, .ticker, .news, .lower, .pop].contains($0.kind) || $0.kind.isPicture
                        }
                        GraphicBitmap(
                            layers: visible, size: pixel, time: animated ? t : visible.map(\.start).max() ?? t
                        )
                        .equatable().allowsHitTesting(false)
                    }
                    if editing && editor.drawingGraphic {
                        Path { path in
                            path.addLines(stroke.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) })
                        }.stroke(.red, lineWidth: 3)
                            .contentShape(Rectangle()).gesture(
                                DragGesture(minimumDistance: 1).onChanged { v in
                                    stroke.append(
                                        .init(time: 0, x: v.location.x / size.width, y: v.location.y / size.height))
                                }.onEnded { _ in
                                    defer { stroke = [] }
                                    guard stroke.count > 1, editor.duration > t else { return }
                                    var g = GraphicLayer(.pen, start: t, duration: min(3, editor.duration - t))
                                    g.path = stroke
                                    editor.addGraphic(g)
                                })
                    } else if editing {
                        ForEach(visible) { g in handle(g, size, t) }
                    }
                }.frame(width: size.width, height: size.height).clipped()
            }
            .aspectRatio(ratio.map { CGFloat($0) }, contentMode: .fit)
            .allowsHitTesting(editing)
            .task(id: path) {
                sourceRatio = nil
                guard let path,
                    let track = try? await AVURLAsset(url: URL(fileURLWithPath: path)).loadTracks(withMediaType: .video)
                        .first,
                    let size = try? await track.load(.naturalSize),
                    let transform = try? await track.load(.preferredTransform),
                    !Task.isCancelled
                else { return }
                let bounds = CGRect(origin: .zero, size: size).applying(transform)
                if bounds.height > 0 { sourceRatio = bounds.width / bounds.height }
            }
        }
    }
    func handle(_ g: GraphicLayer, _ size: CGSize, _ t: Double) -> some View {
        let p = g.center(t)
        let selected = g.id == editor.selectedGraphicID
        let w = min(size.width * 0.9, min(size.width, size.height) * 0.32 * g.scale)
        return RoundedRectangle(cornerRadius: 4).strokeBorder(
            .teal.opacity(selected ? 1 : 0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 3])
        )
        .frame(width: w, height: w * 0.7)
        .contentShape(Rectangle())
        .onTapGesture { editor.selectedGraphicID = g.id }
        .gesture(move(g, size, false))
        .overlay(alignment: .bottomTrailing) {
            if selected && !g.locked { Circle().fill(.teal).frame(width: 13, height: 13).gesture(move(g, size, true)) }
        }
        .position(x: size.width * p.x, y: size.height * p.y)
    }
    func move(_ g: GraphicLayer, _ size: CGSize, _ resize: Bool) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { v in
            guard !g.locked, var copy = editor.project.graphicLayers.first(where: { $0.id == g.id }) else { return }
            editor.selectedGraphicID = g.id
            if resize {
                copy.scale = min(4, max(0.1, copy.scale + v.translation.width * 5 / min(size.width, size.height)))
            } else {
                copy.x = min(1, max(0, copy.x + v.translation.width / size.width))
                copy.y = min(1, max(0, copy.y + v.translation.height / size.height))
            }
            draft = copy
        }.onEnded { _ in
            if let draft { editor.replaceGraphic(draft) }
            draft = nil
        }
    }
}
