// Renders the app icon (1024px PNG) — usage: swift scripts/make-icon.swift out.png
// Minimal black & white: an open book seen from above, with the camera lens over it.
import AppKit
let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)                 // macOS icon grid
NSColor(white: 0.07, alpha: 1).setFill()
NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).fill()

NSColor.white.setStroke(); NSColor.white.setFill()
let lw: CGFloat = 34, cx = S / 2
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
let ring = NSBezierPath(ovalIn: NSRect(x: cx - r, y: ly - r, width: 2 * r, height: 2 * r)); ring.lineWidth = lw; ring.stroke()
NSBezierPath(ovalIn: NSRect(x: cx - 22, y: ly - 22, width: 44, height: 44)).fill()
NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
