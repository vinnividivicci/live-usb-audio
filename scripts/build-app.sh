#!/bin/bash
# Based on Audio Router Lite, Copyright (c) 2026 Rexcain, GPL-3.0-or-later.
# Modified for Live USB Audio, 2026-12-30 and 2026-12-31.
# Builds "Live USB Audio.app" into ./build using SwiftPM (works with Command Line Tools only; Xcode not required).
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Live USB Audio"
EXEC="AudioRouterLite"
VERSION="0.2.1"
OUT="build/${APP_NAME}.app"

# Universal binary (Apple Silicon + Intel) by default. ARCHS="arm64" ./scripts/build-app.sh builds one slice only.
ARCHS="${ARCHS:-arm64 x86_64}"
SCRATCH="${SCRATCH:-.build}"
SLICES=()
for ARCH in $ARCHS; do
    echo "==> Compiling (release, $ARCH)"
    swift build -c release --scratch-path "$SCRATCH" --product "$EXEC" --triple "$ARCH-apple-macosx15.0"
    SLICES+=("$(swift build -c release --scratch-path "$SCRATCH" --triple "$ARCH-apple-macosx15.0" --show-bin-path)/$EXEC")
done

echo "==> Assembling bundle"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
lipo -create "${SLICES[@]}" -output "$OUT/Contents/MacOS/$EXEC"
# Debug symbols contain the full paths of the build machine, including the user name.
strip -S -x "$OUT/Contents/MacOS/$EXEC"
if grep -aqF -e "$HOME" -e "$(pwd)" "$OUT/Contents/MacOS/$EXEC"; then echo "error: the app still contains local paths" >&2; exit 1; fi
lipo -info "$OUT/Contents/MacOS/$EXEC"
cp Assets/macOS/AppIcon.icns "$OUT/Contents/Resources/AppIcon.icns"
# The GPL requires the license to travel with the app.
cp LICENSE "$OUT/Contents/Resources/LICENSE.txt"
cp ACKNOWLEDGEMENTS.md "$OUT/Contents/Resources/ACKNOWLEDGEMENTS.md"

cat > "$OUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>io.github.live-usb-audio</string>
    <key>CFBundleExecutable</key><string>${EXEC}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>NSHumanReadableCopyright</key><string>Original work © 2026 Rexcain. Modifications © 2026 the Live USB Audio contributors. GPL-3.0-or-later.</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Live USB Audio sends the microphone you select to the TV or speakers you select. Audio is never recorded or sent anywhere.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Live USB Audio listens to the music playing on this Mac to find the song's key. The sound is never recorded or sent anywhere.</string>
</dict>
</plist>
PLIST

echo "==> Signing (ad-hoc)"
codesign --force --sign - "$OUT"
codesign --verify --verbose=1 "$OUT"

echo "==> Done: $OUT"
