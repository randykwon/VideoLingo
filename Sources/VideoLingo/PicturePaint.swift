import AppKit
import VideoLingoCore

/// 비율·비교·숫자·장소 그림을 그립니다. 미리보기와 내보내기가 같은 그림을 씁니다.
enum PicturePaint {
    private static let dark = NSColor(srgbRed: 0.04, green: 0.06, blue: 0.12, alpha: 0.88)

    /// 원점은 그림 가운데, y는 아래로 갑니다. `u`는 그래픽 한 칸의 크기입니다.
    static func draw(_ g: GraphicLayer, in c: CGContext, unit u: Double, elapsed: Double, ink: NSColor) {
        // 0.9초 동안 자라고, 끝나기 0.25초 전부터 사라집니다.
        let grow = 1 - pow(1 - min(1, max(0, elapsed / 0.9)), 3)
        c.setAlpha(g.opacity * min(1, elapsed / 0.15 + 0.2) * min(1, max(0, (g.duration - elapsed) / 0.25)))
        let figures = g.figures ?? []

        func panel(_ rect: CGRect, _ radius: Double) {
            c.setFillColor(dark.cgColor)
            c.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            c.fillPath()
        }
        /// 칸보다 넓은 글은 줄여서 넣습니다.
        func text(_ s: String, at p: CGPoint, size: Double, width: Double, color: NSColor = .white, weight: NSFont.Weight = .heavy) {
            guard !s.isEmpty else { return }
            func made(_ size: Double) -> NSAttributedString {
                .init(string: s, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color])
            }
            var label = made(size)
            if label.size().width > width { label = made(size * width / label.size().width) }
            let box = label.size()
            label.draw(at: .init(x: p.x - box.width / 2, y: p.y - box.height / 2))
        }

        switch g.kind {
        case .gauge:
            guard let f = figures.first else { return }
            let titled = !g.text.isEmpty
            panel(CGRect(x: -2 * u, y: -2 * u, width: 4 * u, height: titled ? 4.9 * u : 4 * u), u * 0.45)
            let ring = CGRect(x: -1.45 * u, y: -1.45 * u, width: 2.9 * u, height: 2.9 * u)
            c.setLineWidth(u * 0.46)
            c.setLineCap(.butt)
            c.setStrokeColor(NSColor.white.withAlphaComponent(0.2).cgColor)
            c.strokeEllipse(in: ring)
            c.setStrokeColor(ink.cgColor)
            c.addArc(center: .zero, radius: 1.45 * u, startAngle: -.pi / 2, endAngle: -.pi / 2 + 2 * .pi * min(1, f.value / 100) * grow, clockwise: false)
            c.strokePath()
            text(f.shown(grow), at: .zero, size: u * 0.88, width: 2.2 * u)
            text(g.text, at: .init(x: 0, y: 2.3 * u), size: u * 0.55, width: 3.6 * u, weight: .bold)

        case .bars:
            let shown = Array(figures.prefix(4)), top = shown.map(\.value).max() ?? 0
            guard top > 0 else { return }
            let step = 1.75 * u, tall = 2.5 * u, base = 1.45 * u, half = max(2, Double(shown.count) * step / 2 + 0.25 * u)
            let title = g.text.isEmpty ? 0 : 0.85 * u
            panel(CGRect(x: -half, y: -2.05 * u - title, width: half * 2, height: 4.4 * u + title), u * 0.45)
            text(g.text, at: .init(x: 0, y: -2.35 * u), size: u * 0.55, width: half * 2 - u * 0.4, weight: .bold)
            for (i, f) in shown.enumerated() {
                let x = (Double(i) - Double(shown.count - 1) / 2) * step
                // 0에서 시작하는 같은 눈금이라 막대 길이가 값의 비와 같습니다.
                let height = tall * f.value / top * grow
                c.setFillColor((f.value == top ? ink : NSColor.white.withAlphaComponent(0.55)).cgColor)
                c.fill(CGRect(x: x - 0.5 * u, y: base - height, width: u, height: height))
                text(f.shown(grow), at: .init(x: x, y: base - height - 0.36 * u), size: u * 0.5, width: step * 0.94)
                text(f.label, at: .init(x: x, y: base + 0.42 * u), size: u * 0.46, width: step * 0.92, weight: .bold)
            }
            c.setFillColor(NSColor.white.withAlphaComponent(0.7).cgColor)
            c.fill(CGRect(x: -half + 0.25 * u, y: base, width: half * 2 - 0.5 * u, height: max(1, u * 0.05)))

        case .count:
            guard let f = figures.first else { return }
            let titled = !g.text.isEmpty, arrow = g.trend == nil ? 0.0 : 1.1 * u
            panel(CGRect(x: -2.3 * u, y: -1.05 * u, width: 4.6 * u, height: titled ? 2.75 * u : 2.1 * u), u * 0.45)
            text(f.shown(grow), at: .init(x: arrow / 2, y: 0), size: u * 1.45, width: 4.1 * u - arrow, color: ink)
            text(g.text, at: .init(x: 0, y: 1.15 * u), size: u * 0.55, width: 4.1 * u, weight: .bold)
            if let trend = g.trend {
                // 늘면 위로, 줄면 아래로 움직이며 나타나는 화살표.
                let way = trend > 0 ? -1.0 : 1.0
                c.saveGState()
                c.translateBy(x: -1.65 * u, y: way * (grow - 1) * u * 0.8)
                c.setFillColor(NSColor.white.cgColor)
                c.addLines(between: [
                    .init(x: 0, y: way * 0.62 * u), .init(x: 0.46 * u, y: way * 0.06 * u), .init(x: 0.17 * u, y: way * 0.06 * u), .init(x: 0.17 * u, y: -way * 0.6 * u),
                    .init(x: -0.17 * u, y: -way * 0.6 * u), .init(x: -0.17 * u, y: way * 0.06 * u), .init(x: -0.46 * u, y: way * 0.06 * u),
                ])
                c.closePath()
                c.fillPath()
                c.restoreGState()
            }

        case .place:
            // 핀이 떨어져 닿으면 물결이 퍼집니다. 실제 지도 위치를 뜻하지는 않습니다.
            let fall = min(1, elapsed / 0.35), drop = -(1 - fall * fall) * 3 * u
            let bounce = elapsed > 0.35 && elapsed < 0.6 ? -sin((elapsed - 0.35) / 0.25 * .pi) * 0.3 * u : 0
            if elapsed > 0.35 {
                let wave = ((elapsed - 0.35) / 1.4).truncatingRemainder(dividingBy: 1)
                c.setStrokeColor(ink.withAlphaComponent(1 - wave).cgColor)
                c.setLineWidth(u * 0.1)
                c.strokeEllipse(in: CGRect(x: -wave * 1.7 * u, y: u - wave * 0.6 * u, width: wave * 3.4 * u, height: wave * 1.2 * u))
            }
            c.saveGState()
            c.translateBy(x: 0, y: drop + bounce)
            c.setShadow(offset: .zero, blur: u * 0.15, color: NSColor.black.withAlphaComponent(0.7).cgColor)
            c.setFillColor(ink.cgColor)
            c.move(to: .init(x: 0, y: u))
            c.addCurve(to: .init(x: -0.85 * u, y: -0.75 * u), control1: .init(x: -0.2 * u, y: 0.4 * u), control2: .init(x: -0.85 * u, y: 0))
            c.addArc(center: .init(x: 0, y: -0.75 * u), radius: 0.85 * u, startAngle: .pi, endAngle: 0, clockwise: false)
            c.addCurve(to: .init(x: 0, y: u), control1: .init(x: 0.85 * u, y: 0), control2: .init(x: 0.2 * u, y: 0.4 * u))
            c.fillPath()
            c.restoreGState()
            c.setFillColor(dark.cgColor)
            c.fillEllipse(in: CGRect(x: -0.34 * u, y: -1.09 * u + drop + bounce, width: 0.68 * u, height: 0.68 * u))
            let width = min(4.4 * u, Double(g.text.count) * 0.68 * u + 0.8 * u)
            panel(CGRect(x: -width / 2, y: 1.35 * u, width: width, height: 1.05 * u), u * 0.5)
            text(g.text, at: .init(x: 0, y: 1.87 * u), size: u * 0.66, width: width - 0.5 * u)
        default: break
        }
    }
}
