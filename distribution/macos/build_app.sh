#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
GUI_DIR="${GUI_DIR:-${ROOT_DIR}}"
PRODUCT_NAME="${PRODUCT_NAME:-TranscribeGUI}"
APP_NAME="${APP_NAME:-Transcribe Media}"
BUNDLE_ID="${BUNDLE_ID:-com.jaewon.transcribemedia}"
APP_VERSION="${APP_VERSION:-0.1.0}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/macos}"
PREPARE_RUNTIME="${PREPARE_RUNTIME:-${ROOT_DIR}/distribution/macos/prepare_runtime.sh}"
SWIFT_SCRATCH_PATH="${SWIFT_SCRATCH_PATH:-}"

BUILD_DIR="${SWIFT_SCRATCH_PATH:-${GUI_DIR}/.build}"
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${BUILD_DIR}/clang-module-cache}"
export CLANG_MODULE_CACHE_PATH

find_release_binary() {
  local build_dir="$1"
  local product="$2"
  find "$build_dir" -type f -path "*/release/${product}" | head -n 1
}

mkdir -p "$OUT_DIR"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

build_args=(swift build --package-path "$GUI_DIR" -c release --product "$PRODUCT_NAME" --disable-sandbox)
if [ -n "$SWIFT_SCRATCH_PATH" ]; then
  build_args+=(--scratch-path "$SWIFT_SCRATCH_PATH")
fi
"${build_args[@]}" >&2

BIN_PATH="$(find_release_binary "$BUILD_DIR" "$PRODUCT_NAME")"
if [ -z "$BIN_PATH" ] || [ ! -f "$BIN_PATH" ]; then
  echo "release binary를 찾지 못했습니다: $PRODUCT_NAME" >&2
  echo "build_dir=$BUILD_DIR" >&2
  exit 1
fi

APP_BUNDLE="$OUT_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$PRODUCT_NAME"
"$PREPARE_RUNTIME" "$RESOURCES_DIR" >&2
chmod +x "$MACOS_DIR/$PRODUCT_NAME" "$RESOURCES_DIR/run_transcribe_ko.sh"

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>${PRODUCT_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${APP_VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "$APP_BUNDLE"
