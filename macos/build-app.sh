#!/usr/bin/env bash
# Builds "Whisper Dictation.app" from the Swift package.
#   ./build-app.sh            → build into macos/build/
#   ./build-app.sh --install  → additionally copy to /Applications and launch
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

APP_NAME="Whisper Dictation"
APP="$HERE/build/$APP_NAME.app"
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "▸ Kompiliere (release) …"
swift build -c release

echo "▸ Baue App-Bundle …"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/WhisperDictation" "$APP/Contents/MacOS/WhisperDictation"
cp "$HERE/Resources/Info.plist" "$APP/Contents/Info.plist"

# SwiftPM resource bundles of dependencies
find "$BIN_DIR" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP/Contents/Resources/" \;

# Icon
ICONSET="$HERE/build/AppIcon.iconset"
if [[ ! -f "$HERE/build/AppIcon.icns" ]]; then
  swift "$HERE/scripts/make-icon.swift" "$ICONSET" >/dev/null
  iconutil -c icns "$ICONSET" -o "$HERE/build/AppIcon.icns"
fi
cp "$HERE/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Signing: use a (non-revoked) Apple Development identity if available – keeps the privacy
# permissions stable across rebuilds. Falls back to ad-hoc signing.
ENTITLEMENTS="$HERE/Resources/WhisperDictation.entitlements"
SIGNED=""
CANDIDATES="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2}')}"
for IDENTITY in $CANDIDATES; do
  codesign --force --deep --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP" 2>/dev/null || continue
  ASSESSMENT="$(spctl -a -vv -t exec "$APP" 2>&1 || true)"
  if [[ "$ASSESSMENT" == *REVOKED* ]]; then
    echo "  (Zertifikat ${IDENTITY:0:8}… ist widerrufen – übersprungen)"
    continue
  fi
  SIGNED="$IDENTITY"
  echo "▸ Signiert mit Apple-Development-Zertifikat ${IDENTITY:0:8}…"
  break
done
if [[ -z "$SIGNED" ]]; then
  echo "▸ Signiere ad-hoc …"
  codesign --force --deep --entitlements "$ENTITLEMENTS" --sign - "$APP"
fi

echo "✓ $APP"

if [[ "${1:-}" == "--dmg" ]]; then
  echo "▸ Baue DMG …"
  STAGE="$HERE/build/dmg"
  DMG="$HERE/build/Whisper-Dictation.dmg"
  rm -rf "$STAGE" "$DMG"
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Programme"
  hdiutil create -volname "Whisper Dictation" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  echo "✓ $DMG ($(du -h "$DMG" | cut -f1))"
fi

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ Installiere nach /Applications …"
  pkill -x WhisperDictation 2>/dev/null || true
  sleep 0.5
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP" "/Applications/$APP_NAME.app"
  open "/Applications/$APP_NAME.app"
  echo "✓ Gestartet"
fi
