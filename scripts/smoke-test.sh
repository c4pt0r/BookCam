#!/usr/bin/env bash
# Headless checks of the built app: Apple OCR + paragraph reflow, vocabulary highlighting.
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="${1:-build/BookCam.app/Contents/MacOS/BookCam}"
TMP=$(mktemp -d)
cat > "$TMP/page.swift" <<'SWIFT'
import AppKit
let text = """
Category kings are not a recent phenomenon. The entrepreneur who
creates a new category usually ends up dominating it.

Investors reward the company that defines the problem, not the one
with the best product. This is an imperative for every startup.
"""
let img = NSImage(size: NSSize(width: 1600, height: 1000)); img.lockFocus()
NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1600, height: 1000).fill()
let ps = NSMutableParagraphStyle(); ps.lineSpacing = 22
(text as NSString).draw(in: NSRect(x: 80, y: 80, width: 1440, height: 840),
  withAttributes: [.font: NSFont(name: "Georgia", size: 40)!, .foregroundColor: NSColor.black, .paragraphStyle: ps])
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT
swift "$TMP/page.swift" "$TMP/page.png"

echo "==> OCR"
"$BIN" --ocr-test "$TMP/page.png" | tee "$TMP/ocr.txt"
grep -q "Category kings are not a recent phenomenon" "$TMP/ocr.txt"
grep -q "entrepreneur" "$TMP/ocr.txt"
[ "$(grep -c '^$' "$TMP/ocr.txt")" -ge 1 ] || { echo "expected 2 paragraphs"; exit 1; }

echo "==> vocabulary"
"$BIN" --vocab-test "$TMP/ocr.txt" | tee "$TMP/vocab.txt"
grep -q "entrepreneur" "$TMP/vocab.txt"
grep -q "imperative" "$TMP/vocab.txt"
echo "✓ smoke tests passed"
