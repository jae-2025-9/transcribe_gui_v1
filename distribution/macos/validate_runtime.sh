#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
APP_SCRIPT="${APP_SCRIPT:-${ROOT_DIR}/dist/macos/Transcribe Media.app/Contents/Resources/run_transcribe_ko.sh}"
SAMPLE_FILE="${SAMPLE_FILE:-${ROOT_DIR}/tmp/bench/jfk_55s.wav}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/transcribe_runtime_validate_XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -x "$APP_SCRIPT" ]; then
  echo "validation error: app runtime not found: $APP_SCRIPT" >&2
  exit 1
fi

if [ ! -f "$SAMPLE_FILE" ]; then
  echo "validation error: sample file not found: $SAMPLE_FILE" >&2
  exit 1
fi

normal_log="${TMP_DIR}/normal.log"
stall_log="${TMP_DIR}/stall.log"
stall_ffmpeg="${TMP_DIR}/stall-ffmpeg.sh"

cat > "$stall_ffmpeg" <<EOF
#!/usr/bin/env bash
sleep 3
exec "${ROOT_DIR}/dist/macos/Transcribe Media.app/Contents/Resources/bin/ffmpeg" "\$@"
EOF
chmod +x "$stall_ffmpeg"

echo "[1/2] normal runtime check"
TRANSCRIBE_OUTPUT_DIR="${TMP_DIR}/normal-out" \
  "$APP_SCRIPT" "$SAMPLE_FILE" >"$normal_log"

grep -q '"type":"job_finished".*"ok":true' "$normal_log"
grep -q '"type":"batch_finished","success":1,"failed":0' "$normal_log"

echo "[2/2] watchdog fail-fast check"
FFMPEG_BIN="$stall_ffmpeg" \
TRANSCRIBE_IDLE_TIMEOUT_SEC=1 \
TRANSCRIBE_MAX_RETRIES=0 \
TRANSCRIBE_OUTPUT_DIR="${TMP_DIR}/stall-out" \
  "$APP_SCRIPT" "$SAMPLE_FILE" >"$stall_log"

grep -q '"type":"job_finished".*"ok":false' "$stall_log"
grep -q '무응답 1s - 중단' "$stall_log"
grep -q '"type":"batch_finished","success":0,"failed":1' "$stall_log"

echo "validation ok: normal path + watchdog fail-fast"
