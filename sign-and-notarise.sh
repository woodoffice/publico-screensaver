#!/usr/bin/env bash
# Signs Publico.saver with your Apple Developer ID Application certificate,
# packages it into a signed macOS .dmg (Publico-Screensaver.dmg), notarises with Apple,
# and staples both the .saver and the .dmg so any Mac can double-click and install cleanly.
#
# Usage (one-time credential setup):
#   xcrun notarytool store-credentials publico-notary --apple-id "YOUR_APPLE_ID" --team-id "94GFS8S62D"
# Then run:
#   ./sign-and-notarise.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SAVER="$ROOT/build/Publico.saver"
DMG="$ROOT/build/Publico-Screensaver.dmg"
STAGE="$ROOT/build/dmg-stage"

DEVELOPER_ID_APPLICATION="${DEVELOPER_ID_APPLICATION:-Developer ID Application: Stanley Wood (94GFS8S62D)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-publico-notary}"

"$ROOT/build.sh"

echo "Signing $SAVER with $DEVELOPER_ID_APPLICATION..."
codesign --force --deep --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" "$SAVER"
codesign --verify --deep --strict --verbose=2 "$SAVER"

echo "Building $DMG..."
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$SAVER" "$STAGE/Publico.saver"
cat > "$STAGE/Install.txt" <<'EOF'
PUBLICO — macOS Screensaver

Double-click Publico.saver to install it in System Settings → Screen Saver.
240 public-domain works in date order, ten for every hour of the day.
EOF

hdiutil create \
  -volname "PUBLICO Screensaver" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "$DMG"
rm -rf "$STAGE"

echo "Signing $DMG..."
codesign --force --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$DMG"
codesign --verify --verbose=2 "$DMG"

echo "Submitting $DMG to Apple notarisation service (profile: $NOTARY_PROFILE)..."
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait

echo "Stapling notarisation ticket..."
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "Ready for distribution: $DMG ($(du -sh "$DMG" | cut -f1))"
