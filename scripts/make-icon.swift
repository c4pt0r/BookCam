// Renders the app icon — usage: swift scripts/make-icon.swift out.png [pixels=1024]
// Each size is drawn natively (not downscaled): lines keep ≥1.6 px and the lens becomes a dot at 16–32 px.
// Minimal black & white: an open book seen from above, with the camera lens over it.
import AppKit
let S: CGFloat = 1024                                   // design space; scaled to the output size
let px = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1024
let k = CGFloat(px) / S
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current!.shouldAntialias = true
let xf = NSAffineTransform(); xf.scale(by: k); xf.concat()
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)                 // macOS icon grid
NSColor(white: 0.07, alpha: 1).setFill()
// Apple's icon shape is a continuous-curvature "squircle", not a circular-arc rounded rect; macOS 26 masks
// icons with it, so a plain rounded rect leaves a dark fringe at the corners. Superellipse n≈5 matches it.
let squircle = NSBezierPath()
let steps = 720, n = 5.0, a = Double(tile.width) / 2, c = (x: Double(tile.midX), y: Double(tile.midY))
for i in 0...steps {
    let t = Double(i) / Double(steps) * 2 * .pi, ct = cos(t), st = sin(t)
    let x = c.x + a * (ct < 0 ? -1 : 1) * pow(abs(ct), 2 / n), y = c.y + a * (st < 0 ? -1 : 1) * pow(abs(st), 2 / n)
    i == 0 ? squircle.move(to: NSPoint(x: x, y: y)) : squircle.line(to: NSPoint(x: x, y: y))
}
squircle.close(); squircle.fill()

NSColor.white.setStroke(); NSColor.white.setFill()
let lw: CGFloat = max(34, 1.6 / k), cx = S / 2          // never thinner than 1.6 output pixels
// open book: two pages meeting at the spine, gently curved top edges
let book = NSBezierPath(); book.lineWidth = lw; book.lineJoinStyle = .round; book.lineCapStyle = .round
let base: CGFloat = 270, top: CGFloat = 530, half: CGFloat = 260, sag: CGFloat = 36
for s in [-1.0, 1.0] as [CGFloat] {
    // pages sag into the spine: outer corners sit higher than the spine
    book.move(to: NSPoint(x: cx, y: base - sag))
    book.curve(to: NSPoint(x: cx + s * half, y: base), controlPoint1: NSPoint(x: cx + s * 90, y: base),
               controlPoint2: NSPoint(x: cx + s * 180, y: base + 14))
    book.line(to: NSPoint(x: cx + s * half, y: top))
    book.curve(to: NSPoint(x: cx, y: top - sag), controlPoint1: NSPoint(x: cx + s * 180, y: top + 14),
               controlPoint2: NSPoint(x: cx + s * 90, y: top))
}
book.move(to: NSPoint(x: cx, y: base - sag)); book.line(to: NSPoint(x: cx, y: top - sag))
book.stroke()
// lens above the book
let r: CGFloat = 70, ly: CGFloat = 705
if px <= 32 {                                            // too small for a ring: a solid lens dot reads better
    let d: CGFloat = 1.15 * r
    NSBezierPath(ovalIn: NSRect(x: cx - d, y: ly - d, width: 2 * d, height: 2 * d)).fill()
} else {
    let ring = NSBezierPath(ovalIn: NSRect(x: cx - r, y: ly - r, width: 2 * r, height: 2 * r)); ring.lineWidth = lw; ring.stroke()
    NSBezierPath(ovalIn: NSRect(x: cx - 22, y: ly - 22, width: 44, height: 44)).fill()
}
NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
