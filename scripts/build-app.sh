#!/usr/bin/env bash
# Build BookCam.app (universal arm64 + x86_64) and package dist/BookCam-<version>.{zip,dmg}
#   VERSION=1.2.3 scripts/build-app.sh      (default: from git tag, else VERSION file + -dev)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
VERSION="${VERSION:-$(git describe --tags --exact-match 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-$(cat VERSION)-dev}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
ARCHS="${ARCHS:-arm64 x86_64}"
OUT=build; DIST=dist; APP="$OUT/BookCam.app"
rm -rf "$OUT" "$DIST"; mkdir -p "$OUT" "$DIST"
echo "==> BookCam $VERSION (build $BUILD) for: $ARCHS"

bins=()
for a in $ARCHS; do
  echo "==> compiling $a"
  swiftc -O -target "$a-apple-macos14.0" Sources/BookCam/main.swift -o "$OUT/BookCam-$a"
  bins+=("$OUT/BookCam-$a")
done

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${bins[@]}" -output "$APP/Contents/MacOS/BookCam"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
cp -R Resources/vocab "$APP/Contents/Resources/"
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"

echo "==> icon"
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
swiftc -O scripts/make-icon.swift -o "$OUT/make-icon"          # one compile, then render every size natively
for s in 16 32 128 256 512; do
  "$OUT/make-icon" "$ICONSET/icon_${s}x${s}.png" $s
  "$OUT/make-icon" "$ICONSET/icon_${s}x${s}@2x.png" $((s*2))
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> sign (ad-hoc)"
codesign --force --deep --sign - "$APP"
codesign --verify --verbose "$APP"

echo "==> package"
ditto -c -k --keepParent "$APP" "$DIST/BookCam-$VERSION.zip"
STAGE="$OUT/dmg"; mkdir -p "$STAGE"; cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "BookCam $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DIST/BookCam-$VERSION.dmg" >/dev/null
(cd "$DIST" && shasum -a 256 * > SHA256SUMS.txt)
ls -lh "$DIST"
