#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="macLink"
BUNDLE_ID="com.maclink.app"
APP_DIR="$ROOT/dist/${APP_NAME}.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
SHADER_SRC="$ROOT/Sources/MacLinkCore/Shaders/Codec4Kernel.metal"

echo "Building MacLinkApp (release)..."
cd "$ROOT"
swift build -c release --product MacLinkApp

BIN="$ROOT/.build/release/MacLinkApp"
if [[ ! -x "$BIN" ]]; then
  echo "error: built binary not found at $BIN" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN" "$MACOS_DIR/MacLinkApp"

if [[ -f "$SHADER_SRC" ]] \
  && xcrun -sdk macosx --find metal >/dev/null 2>&1 \
  && xcrun -sdk macosx --find metallib >/dev/null 2>&1; then
  TMP_SHADER_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_SHADER_DIR"' EXIT
  TMP_AIR="$TMP_SHADER_DIR/Codec4Kernel.air"
  echo "Compiling precompiled Metal library (MacLinkShaders.metallib)..."
  xcrun -sdk macosx metal -mmacosx-version-min=14.0 -fno-fast-math -O2 -c "$SHADER_SRC" -o "$TMP_AIR"
  xcrun -sdk macosx metallib "$TMP_AIR" -o "$RESOURCES_DIR/MacLinkShaders.metallib"
else
  echo "warning: xcrun metal/metallib not installed; skipping MacLinkShaders.metallib" >&2
fi

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>MacLinkApp</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>macLink captures your virtual display framebuffers to stream them over USB to your DisplayLink dock.</string>
</dict>
</plist>
EOF

SIGN_ID="${MACLINK_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/{print $2; exit}' || true)"
fi
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="-"
fi

echo "Signing $APP_DIR with identity: $SIGN_ID"
codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
codesign --verify --verbose=2 "$APP_DIR"

echo "Built: $APP_DIR"
