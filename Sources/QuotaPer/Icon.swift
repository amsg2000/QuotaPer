import AppKit

/// Menu bar glyph: a gauge (speedometer). A dial arc sweeps 240° clockwise from lower left (210°) over the
/// top to lower right (-30°); it fills up to the highest usage among `progresses`, and a needle from the
/// center hub points at the same value. With no usage known only the empty dial and a resting needle show.
/// Drawn as a template image so macOS tints it for light/dark menu bars automatically.
///
/// Metrics (fractions of `size`): dial line 0.13, needle line 0.11 (round caps), hub radius 0.085,
/// ticks at 25 / 50 / 75 % (line 0.06, length 0.07, alpha 0.55), track alpha 0.28, fill clamped to
/// 0.06...1. The dial is open at the bottom, so its center sits r / 4 below the middle to balance the glyph.
func ringIcon(size: CGFloat = 19, progresses: [Double?]) -> NSImage {
    let peak = progresses.compactMap { $0 }.max()
    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        let color = NSColor.black
        let dialWidth = size * 0.13
        let radius = (size - dialWidth) / 2 - size * 0.03
        let center = CGPoint(x: size / 2, y: size / 2 - radius / 4)
        let startAngle: CGFloat = 210, sweep: CGFloat = 240
        func angle(_ fraction: Double) -> CGFloat { startAngle - sweep * CGFloat(fraction) }
        func point(_ degrees: CGFloat, _ r: CGFloat) -> CGPoint {
            let rad = degrees * .pi / 180
            return CGPoint(x: center.x + r * cos(rad), y: center.y + r * sin(rad))
        }
        func stroke(_ path: NSBezierPath, _ width: CGFloat, _ alpha: CGFloat = 1) {
            path.lineWidth = width
            path.lineCapStyle = .round
            color.withAlphaComponent(alpha).setStroke()
            path.stroke()
        }

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: startAngle,
                        endAngle: angle(1), clockwise: true)
        stroke(track, dialWidth, 0.28)

        let fill = peak.map { min(max($0, 0.06), 1) }
        if let fill {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: startAngle,
                          endAngle: angle(fill), clockwise: true)
            stroke(arc, dialWidth)
        }

        // Ticks just inside the dial; the needle reaches into their ring.
        let tickOuter = radius - dialWidth / 2 - size * 0.04
        let tickInner = tickOuter - size * 0.07
        for f in [0.25, 0.5, 0.75] {
            let tick = NSBezierPath()
            tick.move(to: point(angle(f), tickOuter))
            tick.line(to: point(angle(f), tickInner))
            stroke(tick, size * 0.06, 0.55)
        }

        let needle = NSBezierPath()
        needle.move(to: center)
        needle.line(to: point(angle(fill ?? 0), tickOuter - size * 0.06))
        stroke(needle, size * 0.11)

        let hub = size * 0.085
        color.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - hub, y: center.y - hub, width: hub * 2, height: hub * 2)).fill()
        return true
    }
    image.isTemplate = true
    return image
}
