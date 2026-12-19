// Usage: swift Scripts/make-icon.swift <output .iconset dir>
// Draws the QuotaPer app icon at every size macOS needs: a rounded glass square with a gauge
// (dial arc, ticks, needle and hub) matching the menu bar glyph.
import AppKit

func render(pixels: Int) -> Data {
    let s = CGFloat(pixels)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS icon grid: artwork occupies ~80% of the canvas.
    let inset = s * 0.1
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shape = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
    shadow.shadowBlurRadius = s * 0.025
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.014)
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [NSColor(red: 0.33, green: 0.51, blue: 0.98, alpha: 1),
                        NSColor(red: 0.20, green: 0.21, blue: 0.72, alpha: 1),
                        NSColor(red: 0.11, green: 0.12, blue: 0.45, alpha: 1)])!
        .draw(in: shape, angle: -90)

    // Soft highlight in the upper half so the tile reads as glass.
    shape.setClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.20), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)

    // Gauge matching the menu bar glyph (Icon.swift): a 240° dial from lower left over the top to lower
    // right, filled to 68 %, ticks at 25 / 50 / 75 %, a needle at the fill value and a center hub.
    // The dial is open at the bottom, so its center sits r / 4 below the middle.
    let dialWidth = body.width * 0.105
    let radius = body.width * 0.30
    let center = CGPoint(x: s / 2, y: s / 2 - radius / 4)
    let startAngle: CGFloat = 210, sweep: CGFloat = 240, fill: CGFloat = 0.68
    func angle(_ f: CGFloat) -> CGFloat { startAngle - sweep * f }
    func point(_ degrees: CGFloat, _ r: CGFloat) -> CGPoint {
        let rad = degrees * .pi / 180
        return CGPoint(x: center.x + r * cos(rad), y: center.y + r * sin(rad))
    }
    func stroke(_ path: NSBezierPath, _ width: CGFloat, _ alpha: CGFloat) {
        path.lineWidth = width
        path.lineCapStyle = .round
        NSColor.white.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    let track = NSBezierPath()
    track.appendArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: angle(1), clockwise: true)
    stroke(track, dialWidth, 0.22)

    let arc = NSBezierPath()
    arc.appendArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: angle(fill), clockwise: true)
    stroke(arc, dialWidth, 1)

    let tickOuter = radius - dialWidth / 2 - body.width * 0.035
    let tickInner = tickOuter - body.width * 0.06
    for f: CGFloat in [0.25, 0.5, 0.75] {
        let tick = NSBezierPath()
        tick.move(to: point(angle(f), tickOuter))
        tick.line(to: point(angle(f), tickInner))
        stroke(tick, body.width * 0.035, 0.6)
    }

    let needle = NSBezierPath()
    needle.move(to: center)
    needle.line(to: point(angle(fill), tickOuter - body.width * 0.04))
    stroke(needle, body.width * 0.075, 1)

    let hub = body.width * 0.065
    NSColor.white.setFill()
    NSBezierPath(ovalIn: CGRect(x: center.x - hub, y: center.y - hub, width: hub * 2, height: hub * 2)).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512),
                   ("512x512@2x", 1024)] {
    try render(pixels: px).write(to: out.appendingPathComponent("icon_\(name).png"))
}
