#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/macos}"
APP_NAME="${APP_NAME:-Transcribe Media}"
PKG_NAME="${PKG_NAME:-TranscribeMedia.pkg}"
PKG_IDENTIFIER="${PKG_IDENTIFIER:-com.jaewon.transcribemedia.pkg}"
APP_VERSION="${APP_VERSION:-0.1.0}"

mkdir -p "$OUT_DIR"
APP_PATH="$("${ROOT_DIR}/distribution/macos/build_app.sh")"

if [ ! -d "$APP_PATH" ]; then
  echo "앱 번들을 찾지 못했습니다: $APP_PATH" >&2
  exit 1
fi

PKG_PATH="${OUT_DIR}/${PKG_NAME}"
rm -f "$PKG_PATH"

pkgbuild \
  --component "$APP_PATH" \
  --install-location "/Applications" \
  --identifier "$PKG_IDENTIFIER" \
  --version "$APP_VERSION" \
  "$PKG_PATH" >/dev/null

echo "$PKG_PATH"
