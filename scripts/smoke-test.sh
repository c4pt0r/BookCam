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

echo "==> Chinese page, then back to English (language detection)"
cat > "$TMP/zh.swift" <<'SWIFT'
import AppKit
let text = """
他站在窗前，看着外面的雨一点点落下来。这座城市已经很久没有下过这样的雨了，街道上的行人匆匆忙忙，谁也没有注意到他。

第二天早上，他收到了一封信。信封上没有寄件人的名字，只写着一行字：请在周五之前回来。
"""
let img = NSImage(size: NSSize(width: 1400, height: 1000)); img.lockFocus()
NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1400, height: 1000).fill()
let ps = NSMutableParagraphStyle(); ps.lineSpacing = 20
(text as NSString).draw(in: NSRect(x: 80, y: 80, width: 1240, height: 840),
  withAttributes: [.font: NSFont(name: "Songti SC", size: 40) ?? .systemFont(ofSize: 40), .foregroundColor: NSColor.black, .paragraphStyle: ps])
img.unlockFocus()
try! NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
  .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT
swift "$TMP/zh.swift" "$TMP/zh.png"
"$BIN" --ocr-test "$TMP/zh.png" "$TMP/page.png" | tee "$TMP/mixed.txt"
grep -q "这座城市已经很久没有下过这样的雨了" "$TMP/mixed.txt"    # lines joined without a space
grep -q "只写着一行字：请在周五之前回来" "$TMP/mixed.txt"         # short last line kept
grep -q "zh.png \[zh\]" "$TMP/mixed.txt"
grep -q "page.png \[en\]" "$TMP/mixed.txt"
grep -q "Category kings are not a recent phenomenon" "$TMP/mixed.txt"

echo "==> vocabulary"
"$BIN" --vocab-test "$TMP/ocr.txt" | tee "$TMP/vocab.txt"
grep -q "entrepreneur" "$TMP/vocab.txt"
grep -q "imperative" "$TMP/vocab.txt"
echo "✓ smoke tests passed"
