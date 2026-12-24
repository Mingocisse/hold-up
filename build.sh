#!/bin/bash
# Builds Hold-Up, installs it in /Applications and opens it. Use --build-only to skip installing.
set -e
cd "$(dirname "$0")"
ID=com.mingo.trackpad
APP=/Applications/Hold-Up.app
OLD=/Applications/HoldPad.app      # the app's first name
if ! xcrun --find clang >/dev/null 2>&1; then
  echo "Apple's command line tools are needed. Run: xcode-select --install"; exit 1
fi
OUT="$(mktemp -d)/Hold-Up.app"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp Info.plist "$OUT/Contents/"
cp AppIcon.icns "$OUT/Contents/Resources/"
xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 \
  -framework Cocoa -framework QuartzCore -framework CoreAudio -framework ServiceManagement \
  HoldUp.m -o "$OUT/Contents/MacOS/HoldUp"
xattr -cr "$OUT"
if [ "$1" = "--build-only" ]; then echo "Built $OUT"; exit 0; fi

# A real certificate keeps the same identity between builds, so macOS keeps the permission.
CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')"
if [ -z "$CERT" ] || ! codesign --force --sign "$CERT" "$OUT"; then
  CERT=""
  codesign --force --sign - "$OUT"
fi
KEEP=no
if [ -n "$CERT" ] && [ -d "$APP" ] && ! codesign -dv "$APP" 2>&1 | grep -q "Signature=adhoc"; then KEEP=yes; fi

pkill -x HoldPad || true
pkill -x HoldUp || true
rm -rf "$APP" "$OLD"
mv "$OUT" "$APP"
if [ "$KEEP" = no ]; then tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true; fi
open "$APP"
if [ "$KEEP" = yes ]; then echo "Done. Hold-Up is updated and should keep its permission."
else echo "Done. Now allow Hold-Up in System Settings > Privacy & Security (see README.md)."; fi
