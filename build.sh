#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/build"
SAVER="$BUILD_DIR/Publico.saver"
SDK="$(xcrun --show-sdk-path)"
MODULE_CACHE="${SWIFT_MODULE_CACHE:-/tmp/swift-cache}"
mkdir -p "$MODULE_CACHE" "$SAVER/Contents/MacOS" "$SAVER/Contents/Resources"

SOURCES=(
  "$ROOT/Sources/WallModel.swift"
  "$ROOT/Sources/TextureCache.swift"
  "$ROOT/Sources/OverlayRenderer.swift"
  "$ROOT/Sources/MetalWallRenderer.swift"
  "$ROOT/Sources/PublicoScreenSaverView.swift"
)

echo "Compiling Publico.saver (arm64 + x86_64 Universal Binary)..."
COMMON_FLAGS=(
  -O
  -whole-module-optimization
  -emit-library
  -Xlinker -bundle
  -sdk "$SDK"
  -module-cache-path "$MODULE_CACHE"
  -framework AppKit
  -framework ScreenSaver
  -framework Metal
  -framework QuartzCore
  -framework CoreText
  -framework CoreGraphics
  -framework ImageIO
  -framework IOKit
)

swiftc "${COMMON_FLAGS[@]}" -target arm64-apple-macos14.0 "${SOURCES[@]}" -o "$BUILD_DIR/Publico-arm64"
if swiftc "${COMMON_FLAGS[@]}" -target x86_64-apple-macos14.0 "${SOURCES[@]}" -o "$BUILD_DIR/Publico-x86_64" 2>/dev/null; then
  lipo -create "$BUILD_DIR/Publico-arm64" "$BUILD_DIR/Publico-x86_64" -output "$SAVER/Contents/MacOS/Publico"
  rm -f "$BUILD_DIR/Publico-arm64" "$BUILD_DIR/Publico-x86_64"
  echo "Built Universal Binary (arm64 + x86_64)"
else
  mv "$BUILD_DIR/Publico-arm64" "$SAVER/Contents/MacOS/Publico"
  echo "Built arm64 binary"
fi

cp "$ROOT/Info.plist" "$SAVER/Contents/Info.plist"
rsync -a --delete "$ROOT/Resources/" "$SAVER/Contents/Resources/"

# Ad-hoc sign by default for immediate local testing; use sign-and-notarise.sh with Developer ID for release
SIGN_ID="${DEVELOPER_ID_APPLICATION:--}"
codesign --force --deep --options runtime --sign "$SIGN_ID" "$SAVER"
codesign --verify --deep --strict "$SAVER"

echo "Built and verified: $SAVER ($(du -sh "$SAVER" | cut -f1))"
