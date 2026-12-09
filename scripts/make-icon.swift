// Draws the app icon at every size macOS uses: a bookmark inside a two-way sync ring.
// Run from the repository root: swift scripts/make-icon.swift
import AppKit

let set = URL(fileURLWithPath: "BookmarkSync/Assets.xcassets/AppIcon.appiconset")

func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The macOS app icon outline: an 824-point rounded square on the 1024-point canvas.
func squircle(_ r: NSRect) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: r.width * 0.225, yRadius: r.height * 0.225) }

/// One arc of the ring, running counterclockwise, with an arrowhead where it ends.
func arrow(from start: CGFloat, to end: CGFloat, center c: NSPoint, radius r: CGFloat, width w: CGFloat) {
    let arc = NSBezierPath()
    // Run a little past the arrowhead's base so the two shapes overlap instead of meeting edge to edge.
    arc.appendArc(withCenter: c, radius: r, startAngle: start, endAngle: end + w * 0.6 / r * 180 / .pi, clockwise: false)
    arc.lineWidth = w
    arc.stroke()
    let a = end * .pi / 180
    let tip = NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
    let along = NSPoint(x: -sin(a), y: cos(a)), out = NSPoint(x: cos(a), y: sin(a))
    let head = NSBezierPath(), half = w * 1.35, length = w * 1.9
    head.move(to: NSPoint(x: tip.x + out.x * half, y: tip.y + out.y * half))
    head.line(to: NSPoint(x: tip.x + along.x * length, y: tip.y + along.y * length))
    head.line(to: NSPoint(x: tip.x - out.x * half, y: tip.y - out.y * half))
    head.close()
    head.fill()
}

/// Draws on a 1024-point canvas. `k` converts points to pixels, for effects that ignore the transform.
func draw(_ k: CGFloat) {
    let body = squircle(NSRect(x: 100, y: 100, width: 824, height: 824))

    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = NSColor(white: 0, alpha: 0.32)
    drop.shadowBlurRadius = 22 * k
    drop.shadowOffset = NSSize(width: 0, height: -9 * k)
    drop.set()
    srgb(0x2A55E0).setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [srgb(0x4FA8FF), srgb(0x2A4FDB)])!.draw(in: body, angle: -90)
    NSGradient(colors: [NSColor(white: 1, alpha: 0.18), NSColor(white: 1, alpha: 0)])!
        .draw(in: squircle(NSRect(x: 100, y: 100, width: 824, height: 824)), relativeCenterPosition: NSPoint(x: 0, y: 0.9))

    let center = NSPoint(x: 512, y: 512)
    srgb(0xF5F8FF).set()
    arrow(from: 28, to: 150, center: center, radius: 292, width: 50)
    arrow(from: 208, to: 330, center: center, radius: 292, width: 50)

    let ribbon = NSBezierPath()
    let left: CGFloat = 404, right: CGFloat = 620, top: CGFloat = 668, bottom: CGFloat = 356, notch: CGFloat = 84, round: CGFloat = 30
    ribbon.move(to: NSPoint(x: left, y: bottom))
    ribbon.line(to: NSPoint(x: left, y: top - round))
    ribbon.appendArc(from: NSPoint(x: left, y: top), to: NSPoint(x: left + round, y: top), radius: round)
    ribbon.line(to: NSPoint(x: right - round, y: top))
    ribbon.appendArc(from: NSPoint(x: right, y: top), to: NSPoint(x: right, y: top - round), radius: round)
    ribbon.line(to: NSPoint(x: right, y: bottom))
    ribbon.line(to: NSPoint(x: (left + right) / 2, y: bottom + notch))
    ribbon.close()
    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = NSColor(white: 0, alpha: 0.25)
    lift.shadowBlurRadius = 14 * k
    lift.shadowOffset = NSSize(width: 0, height: -6 * k)
    lift.set()
    srgb(0xFF7A1A).setFill()
    ribbon.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [srgb(0xFFA23A), srgb(0xFF6A10)])!.draw(in: ribbon, angle: -90)
}

func png(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        .retagging(with: .sRGB)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    let k = CGFloat(pixels) / 1024
    let scale = NSAffineTransform()
    scale.scale(by: k)
    scale.concat()
    draw(k)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try png(points * scale).write(to: set.appending(path: name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
    }
}
let info = ["author": "xcode", "version": 1] as [String: Any]
try JSONSerialization.data(withJSONObject: ["images": images, "info": info], options: [.prettyPrinted, .sortedKeys])
    .write(to: set.appending(path: "Contents.json"))
try JSONSerialization.data(withJSONObject: ["info": info], options: [.prettyPrinted, .sortedKeys])
    .write(to: set.deletingLastPathComponent().appending(path: "Contents.json"))
print("Wrote \(images.count) images to \(set.path)")
