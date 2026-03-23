#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/macos}"
APP_NAME="${APP_NAME:-Transcribe Media}"
VOL_NAME="${VOL_NAME:-Transcribe Media}"
DMG_NAME="${DMG_NAME:-TranscribeMedia.dmg}"
README_TXT_SRC="${README_TXT_SRC:-${ROOT_DIR}/distribution/macos/INSTALL.txt}"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

APP_PATH="${OUT_DIR}/${APP_NAME}.app"
"${ROOT_DIR}/distribution/macos/build_app.sh" >/dev/null
if [ ! -d "$APP_PATH" ]; then
  echo "앱 번들을 찾지 못했습니다: $APP_PATH" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
cp -R "$APP_PATH" "$STAGE_DIR/${APP_NAME}.app"
[ -f "$README_TXT_SRC" ] && cp "$README_TXT_SRC" "$STAGE_DIR/Read Me.txt"
ln -s /Applications "$STAGE_DIR/Applications"

DMG_PATH="$OUT_DIR/$DMG_NAME"
rm -f "$DMG_PATH"

# `hdiutil create -srcfolder` attaches a temporary image device, which can fail in
# sandboxed environments. Use a makehybrid -> convert flow which does not require
# device attach and is stable in CI/sandbox runs.
TMP_IMG="$OUT_DIR/.${DMG_NAME}.tmp.iso"
rm -f "$TMP_IMG"
hdiutil makehybrid \
  -hfs -iso -joliet \
  -default-volume-name "$VOL_NAME" \
  -hfs-volume-name "$VOL_NAME" \
  -iso-volume-name "$VOL_NAME" \
  -joliet-volume-name "$VOL_NAME" \
  -o "$TMP_IMG" \
  "$STAGE_DIR" >/dev/null

hdiutil convert "$TMP_IMG" -format UDZO -o "$DMG_PATH" >/dev/null
rm -f "$TMP_IMG"

echo "$DMG_PATH"
