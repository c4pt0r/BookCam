// Renders the app icon (1024px PNG) — usage: swift scripts/make-icon.swift out.png
import AppKit
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 100, dy: 100)
let bg = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(calibratedRed: 0.13, green: 0.36, blue: 0.86, alpha: 1),
                    NSColor(calibratedRed: 0.05, green: 0.18, blue: 0.52, alpha: 1)])!.draw(in: bg, angle: -90)
let cfg = NSImage.SymbolConfiguration(pointSize: 470, weight: .regular)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
if let sym = NSImage(systemSymbolName: "book.pages", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
    let s = sym.size
    sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2 + 20, width: s.width, height: s.height))
}
// small "translate" badge
let badge = NSRect(x: rect.maxX - 300, y: rect.minY + 60, width: 240, height: 240)
NSColor(calibratedRed: 1, green: 0.62, blue: 0.1, alpha: 1).setFill(); NSBezierPath(ovalIn: badge).fill()
let bcfg = NSImage.SymbolConfiguration(pointSize: 130, weight: .bold).applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
if let t = NSImage(systemSymbolName: "character.book.closed.zh", accessibilityDescription: nil)?.withSymbolConfiguration(bcfg)
            ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?.withSymbolConfiguration(bcfg) {
    let s = t.size; t.draw(in: NSRect(x: badge.midX - s.width / 2, y: badge.midY - s.height / 2, width: s.width, height: s.height))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
