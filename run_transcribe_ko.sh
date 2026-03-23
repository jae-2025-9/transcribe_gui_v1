#!/usr/bin/env bash
set -euo pipefail

# Finder/GUI launches often provide a minimal PATH without Homebrew bins.
PATH="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
for p in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin /usr/local/sbin; do
  case ":$PATH:" in
    *":$p:"*) ;;
    *) PATH="$p:$PATH" ;;
  esac
done
export PATH

SCRIPT_PATH="$0"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "${SCRIPT_DIR}/scripts/transcribe_scheduler.py" ]; then
  SCHEDULER="${SCRIPT_DIR}/scripts/transcribe_scheduler.py"
elif [ -f "${SCRIPT_DIR}/transcribe_scheduler.py" ]; then
  SCHEDULER="${SCRIPT_DIR}/transcribe_scheduler.py"
else
  SCHEDULER="${SCRIPT_DIR}/scripts/transcribe_scheduler.py"
fi

if [ -f "${SCRIPT_DIR}/run_transcribe_ko.sh" ]; then
  PROJECT_ROOT="$SCRIPT_DIR"
elif [ -f "${SCRIPT_DIR}/../run_transcribe_ko.sh" ]; then
  PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
else
  PROJECT_ROOT="$PWD"
fi

# Engine modes:
# - hybrid: Max utilization: mlx workers + cpp(cpu) workers
# - mlx: MLX only
# - qwen: Qwen3-ASR via MLX
# - cpp: whisper.cpp CPU only
# - cpp_ane: whisper.cpp CoreML/Metal only
# - auto: single-file fallback chain (mlx -> cpp)
ENGINE="${TRANSCRIBE_ENGINE:-mlx}"

USER_SET_MLX_WORKERS=0
USER_SET_CPU_WORKERS=0
USER_SET_ANE_WORKERS=0
USER_SET_MAX_WORKERS=0
[ -n "${MLX_WORKERS+x}" ] && USER_SET_MLX_WORKERS=1
[ -n "${CPU_WORKERS+x}" ] && USER_SET_CPU_WORKERS=1
[ -n "${ANE_WORKERS+x}" ] && USER_SET_ANE_WORKERS=1
[ -n "${TRANSCRIBE_MAX_WORKERS+x}" ] && USER_SET_MAX_WORKERS=1

MLX_WORKERS="${MLX_WORKERS:-4}"
CPU_WORKERS="${CPU_WORKERS:-0}"
ANE_WORKERS="${ANE_WORKERS:-0}"
TRANSCRIBE_MAX_WORKERS="${TRANSCRIBE_MAX_WORKERS:-4}"
TRANSCRIBE_IDLE_TIMEOUT_SEC="${TRANSCRIBE_IDLE_TIMEOUT_SEC:-300}"
TRANSCRIBE_MAX_RETRIES="${TRANSCRIBE_MAX_RETRIES:-2}"
TRANSCRIBE_KILL_GRACE_SEC="${TRANSCRIBE_KILL_GRACE_SEC:-8}"
TRANSCRIBE_OUTPUT_DIR="${TRANSCRIBE_OUTPUT_DIR:-}"

MLX_PYTHON="${MLX_PYTHON:-}"
MLX_MODEL_REPO="${MLX_MODEL_REPO:-mlx-community/whisper-large-v3-turbo}"
TRANSCRIBE_LANGUAGE="${TRANSCRIBE_LANGUAGE:-ko}"

CPP_MODEL="${CPP_MODEL:-}"
CPP_CORE="${CPP_CORE:-}"
WHISPER_CLI="${WHISPER_CLI:-}"
CPP_COREML_ENCODER="${CPP_COREML_ENCODER:-}"
CPP_THREADS="${CPP_THREADS:-$(sysctl -n hw.logicalcpu 2>/dev/null || printf '8')}"
QWEN_PYTHON="${QWEN_PYTHON:-}"
QWEN_ASR_MODEL="${QWEN_ASR_MODEL:-}"
QWEN_MAX_NEW_TOKENS="${QWEN_MAX_NEW_TOKENS:-512}"
QWEN_HEARTBEAT_SEC="${QWEN_HEARTBEAT_SEC:-20}"
QWEN_CHUNK_SEC="${QWEN_CHUNK_SEC:-180}"
MLX_HEALTH_CACHE=""

usage() {
  cat <<'EOF'
사용법:
  환경 진단:
    run_transcribe_ko.sh --doctor

  단일 파일:
    run_transcribe_ko.sh "/absolute/path/to/media"

  다중 파일:
    run_transcribe_ko.sh "/path/a.mp3" "/path/b.mp4" ...

환경 변수:
  TRANSCRIBE_ENGINE=mlx|qwen|hybrid|cpp|cpp_ane|auto   (기본: mlx)
  MLX_WORKERS=4   CPU_WORKERS=0   ANE_WORKERS=0
  TRANSCRIBE_MAX_WORKERS=4
  TRANSCRIBE_IDLE_TIMEOUT_SEC=300
  TRANSCRIBE_MAX_RETRIES=2
  TRANSCRIBE_KILL_GRACE_SEC=8
  TRANSCRIBE_OUTPUT_DIR=/absolute/path/to/output_dir
  MLX_PYTHON=/path/to/python(with mlx_whisper)
  MLX_MODEL_REPO=mlx-community/whisper-large-v3-turbo
  QWEN_PYTHON=/path/to/python(with mlx_qwen3_asr)
  QWEN_ASR_MODEL=Qwen/Qwen3-ASR-1.7B 또는 /absolute/path/to/Qwen3-ASR-1.7B
  CPP_MODEL=/absolute/path/to/ggml-large-v3-turbo-q4_0.bin
  CPP_CORE=/absolute/path/to/@whisper-cpp-node/core
  QWEN_MAX_NEW_TOKENS=512
  QWEN_HEARTBEAT_SEC=20
  QWEN_CHUNK_SEC=180
  TRANSCRIBE_LANGUAGE=ko|auto|en|ja|...
EOF
}

resolve_cmd_or_path() {
  local candidate="${1:-}"
  if [ -z "$candidate" ]; then
    return 1
  fi
  if [[ "$candidate" == */* ]]; then
    [ -x "$candidate" ] || return 1
    printf '%s\n' "$candidate"
    return 0
  fi
  local resolved
  resolved="$(command -v "$candidate" 2>/dev/null || true)"
  if [ -z "$resolved" ]; then
    return 1
  fi
  printf '%s\n' "$resolved"
}

python_has_module() {
  local py="$1"
  local module="$2"
  "$py" - <<'PY' "$module" >/dev/null 2>&1
import importlib.util
import sys

name = sys.argv[1]
raise SystemExit(0 if importlib.util.find_spec(name) else 1)
PY
}

resolve_python_with_module() {
  local module="$1"
  shift
  local item resolved
  for item in "$@"; do
    resolved="$(resolve_cmd_or_path "$item" || true)"
    [ -n "$resolved" ] || continue
    if python_has_module "$resolved" "$module"; then
      printf '%s\n' "$resolved"
      return 0
    fi
  done
  return 1
}

cpp_coreml_encoder_path_for_model() {
  local model_path="${1:-}"
  [ -n "$model_path" ] || return 1

  local base="${model_path%.*}"
  case "$base" in
    *-q[0-9]_[0-9])
      base="${base%-q[0-9]_[0-9]}"
      ;;
  esac

  printf '%s-encoder.mlmodelc\n' "$base"
}

resolve_qwen_cached_model_path() {
  local repo_id="${1:-Qwen/Qwen3-ASR-1.7B}"
  local model_root=""
  case "$repo_id" in
    "Qwen/Qwen3-ASR-1.7B")
      model_root="${HOME}/.cache/huggingface/hub/models--Qwen--Qwen3-ASR-1.7B"
      ;;
    *)
      return 1
      ;;
  esac

  [ -d "${model_root}/snapshots" ] || return 1

  local ref_path snapshot_ref snapshot_path
  ref_path="${model_root}/refs/main"
  if [ -f "$ref_path" ]; then
    snapshot_ref="$(tr -d '\r\n' < "$ref_path")"
    snapshot_path="${model_root}/snapshots/${snapshot_ref}"
    if [ -n "$snapshot_ref" ] && [ -d "$snapshot_path" ]; then
      printf '%s\n' "$snapshot_path"
      return 0
    fi
  fi

  snapshot_path="$(find "${model_root}/snapshots" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort | tail -n 1)"
  [ -n "$snapshot_path" ] || return 1
  printf '%s\n' "$snapshot_path"
}

ensure_runtime_defaults() {
  local -a mlx_candidates=(
    "$MLX_PYTHON"
    "${PROJECT_ROOT}/.venv_mlx/bin/python"
    "${PROJECT_ROOT}/.venv/bin/python"
    "${SCRIPT_DIR}/.venv_mlx/bin/python"
    "${HOME}/.venv_mlx/bin/python"
    "python3"
    "python"
  )
  local -a qwen_candidates=(
    "$QWEN_PYTHON"
    "${PROJECT_ROOT}/.venv_qwen/bin/python"
    "${PROJECT_ROOT}/asr/.venv/bin/python"
    "${PROJECT_ROOT}/.venv/bin/python"
    "${SCRIPT_DIR}/.venv_qwen/bin/python"
    "${HOME}/asr/.venv/bin/python"
    "python3"
    "python"
  )

  MLX_PYTHON="$(resolve_python_with_module mlx_whisper "${mlx_candidates[@]}" || true)"
  QWEN_PYTHON="$(resolve_python_with_module mlx_qwen3_asr "${qwen_candidates[@]}" || true)"

  if [ -z "$QWEN_ASR_MODEL" ]; then
    local -a qwen_model_candidates=(
      "${PROJECT_ROOT}/models/Qwen3-ASR-1.7B"
      "${PROJECT_ROOT}/Qwen3-ASR-1.7B"
      "${PWD}/models/Qwen3-ASR-1.7B"
    )
    local model_path
    for model_path in "${qwen_model_candidates[@]}"; do
      if [ -d "$model_path" ]; then
        QWEN_ASR_MODEL="$model_path"
        break
      fi
    done
    if [ -z "$QWEN_ASR_MODEL" ]; then
      QWEN_ASR_MODEL="$(resolve_qwen_cached_model_path "Qwen/Qwen3-ASR-1.7B" || true)"
    fi
    if [ -z "$QWEN_ASR_MODEL" ]; then
      QWEN_ASR_MODEL="Qwen/Qwen3-ASR-1.7B"
    fi
  elif [ "$QWEN_ASR_MODEL" = "Qwen/Qwen3-ASR-1.7B" ]; then
    QWEN_ASR_MODEL="$(resolve_qwen_cached_model_path "$QWEN_ASR_MODEL" || printf '%s' "$QWEN_ASR_MODEL")"
  fi

  if [ -z "$CPP_MODEL" ]; then
    local -a cpp_model_candidates=(
      "${PROJECT_ROOT}/models/ggml-large-v3-turbo-q4_0.bin"
      "${PROJECT_ROOT}/models/ggml-large-v3-turbo-q5_0.bin"
      "${PROJECT_ROOT}/distribution/assets/models/ggml-large-v3-turbo-q5_0.bin"
      "${PROJECT_ROOT}/dist/macos/Transcribe Media.app/Contents/Resources/models/ggml-large-v3-turbo-q5_0.bin"
      "${PROJECT_ROOT}/dist/macos/Transcribe Media.app/Contents/Resources/models/ggml-large-v3-turbo-q4_0.bin"
      "${PROJECT_ROOT}/distribution/assets/models/ggml-large-v3-turbo.bin"
      "${HOME}/Library/Application Support/alt/models/whisper-cpp/ggml-large-v3-turbo-q4_0.bin"
      "${HOME}/Library/Application Support/alt/models/whisper-cpp/ggml-large-v3-turbo-q5_0.bin"
    )
    local c
    for c in "${cpp_model_candidates[@]}"; do
      if [ -f "$c" ]; then
        CPP_MODEL="$c"
        break
      fi
    done
  fi

  if [ -z "$WHISPER_CLI" ]; then
    local -a whisper_cli_candidates=(
      "${PROJECT_ROOT}/tmp/whisper.cpp-dist/build-macos-release/bin/whisper-cli"
      "${PROJECT_ROOT}/dist/macos/Transcribe Media.app/Contents/Resources/bin/whisper-cli"
      "whisper-cli"
    )
    local c
    for c in "${whisper_cli_candidates[@]}"; do
      WHISPER_CLI="$(resolve_cmd_or_path "$c" || true)"
      if [ -n "$WHISPER_CLI" ]; then
        break
      fi
    done
  fi

  if [ -z "$CPP_CORE" ]; then
    local -a cpp_core_candidates=(
      "/Applications/Alt.app/Contents/Resources/app.asar.unpacked/node_modules/@whisper-cpp-node/core"
      "${HOME}/Applications/Alt.app/Contents/Resources/app.asar.unpacked/node_modules/@whisper-cpp-node/core"
    )
    local c
    for c in "${cpp_core_candidates[@]}"; do
      if [ -f "$c/dist/index.js" ]; then
        CPP_CORE="$c"
        break
      fi
    done
  fi

  if [ -z "$CPP_COREML_ENCODER" ] && [ -n "$CPP_MODEL" ]; then
    local coreml_candidate
    coreml_candidate="$(cpp_coreml_encoder_path_for_model "$CPP_MODEL" || true)"
    if [ -n "$coreml_candidate" ] && [ -d "$coreml_candidate" ]; then
      CPP_COREML_ENCODER="$coreml_candidate"
    fi
  fi
}

print_doctor() {
  ensure_runtime_defaults
  echo "doctor: script=${SCRIPT_PATH}"
  echo "doctor: script_dir=${SCRIPT_DIR}"
  echo "doctor: project_root=${PROJECT_ROOT}"
  echo "doctor: PATH=${PATH}"

  local cmd
  for cmd in ffmpeg ffprobe node python3; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo "doctor: ${cmd}=$(command -v "$cmd")"
    else
      echo "doctor: ${cmd}=NOT_FOUND"
    fi
  done

  if [ -n "$MLX_PYTHON" ]; then
    echo "doctor: MLX_PYTHON=${MLX_PYTHON}"
    if python_has_module "$MLX_PYTHON" "mlx_whisper"; then
      echo "doctor: mlx_whisper=OK"
    else
      echo "doctor: mlx_whisper=MISSING"
    fi
  else
    echo "doctor: MLX_PYTHON=NOT_FOUND"
  fi

  if [ -n "$QWEN_PYTHON" ]; then
    echo "doctor: QWEN_PYTHON=${QWEN_PYTHON}"
    if python_has_module "$QWEN_PYTHON" "mlx_qwen3_asr"; then
      echo "doctor: mlx_qwen3_asr=OK"
    else
      echo "doctor: mlx_qwen3_asr=MISSING"
    fi
  else
    echo "doctor: QWEN_PYTHON=NOT_FOUND"
  fi

  echo "doctor: QWEN_ASR_MODEL=${QWEN_ASR_MODEL}"
  if [[ "$QWEN_ASR_MODEL" == /* ]]; then
    if [ -d "$QWEN_ASR_MODEL" ]; then
      echo "doctor: qwen_model_path=OK"
    else
      echo "doctor: qwen_model_path=MISSING"
    fi
  else
    echo "doctor: qwen_model_source=HF_REPO"
  fi

  echo "doctor: CPP_MODEL=${CPP_MODEL:-NOT_FOUND}"
  echo "doctor: WHISPER_CLI=${WHISPER_CLI:-NOT_FOUND}"
  echo "doctor: CPP_CORE=${CPP_CORE:-NOT_FOUND}"
  echo "doctor: CPP_COREML_ENCODER=${CPP_COREML_ENCODER:-NOT_FOUND}"
}

expand_input_args() {
  local raw
  local -a expanded=()

  for raw in "$@"; do
    if [[ "$raw" == *,* ]]; then
      local -a parts=()
      IFS=',' read -r -a parts <<< "$raw"
      local p
      for p in "${parts[@]}"; do
        # trim leading/trailing whitespace
        p="${p#"${p%%[![:space:]]*}"}"
        p="${p%"${p##*[![:space:]]}"}"
        [ -n "$p" ] && expanded+=("$p")
      done
    else
      expanded+=("$raw")
    fi
  done

  printf '%s\0' "${expanded[@]}"
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "필수 명령이 없습니다: $1 (PATH=$PATH)" >&2
    exit 1
  fi
}

emit_progress() {
  local p="${1:-0}"
  if ! [[ "$p" =~ ^[0-9]+$ ]]; then
    return
  fi
  if [ "$p" -lt 0 ]; then
    p=0
  fi
  if [ "$p" -gt 100 ]; then
    p=100
  fi
  echo "__PROGRESS__:${p}"
}

emit_detail() {
  local msg="${1:-}"
  [ -n "$msg" ] || return 0
  echo "__DETAIL__:${msg}"
}

check_mlx_available() {
  if [ "${MLX_HEALTH_CACHE:-}" = "1" ]; then
    return 0
  fi
  if [ "${MLX_HEALTH_CACHE:-}" = "0" ]; then
    return 1
  fi

  if [ ! -x "$MLX_PYTHON" ]; then
    MLX_HEALTH_CACHE="0"
    return 1
  fi

  # Probe MLX directly with the selected interpreter.
  if "$MLX_PYTHON" - <<'PY' >/dev/null 2>&1
import mlx_whisper
import mlx.core as mx
_ = mx.default_device()
PY
  then
    MLX_HEALTH_CACHE="1"
    return 0
  fi

  MLX_HEALTH_CACHE="0"
  return 1
}

has_audio_stream() {
  local input="$1"
  local probe
  probe="$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$input" 2>/dev/null || true)"
  [ -n "$probe" ]
}

choose_output_paths() {
  local out_dir="$1"
  local stem="$2"
  local lang_tag="$3"
  local idx=0
  local candidate_stem
  local md

  while true; do
    if [ "$idx" -eq 0 ]; then
      candidate_stem="$stem"
    else
      candidate_stem="${stem}_${idx}"
    fi
    md="${out_dir}/${candidate_stem}_transcript_${lang_tag}.md"
    if [ ! -e "$md" ]; then
      CHOSEN_OUT_MD="$md"
      return 0
    fi
    idx=$((idx + 1))
  done
}

whisper_cli_available() {
  [ -n "$WHISPER_CLI" ] && [ -x "$WHISPER_CLI" ]
}

cpp_coreml_available() {
  [ -n "$CPP_COREML_ENCODER" ] && [ -d "$CPP_COREML_ENCODER" ]
}

cpp_gpu_runtime_label() {
  if cpp_coreml_available; then
    printf 'whisper.cpp,coreml+metal\n'
  else
    printf 'whisper.cpp,metal\n'
  fi
}

run_mlx_single() {
  local input="$1"
  local out_md="$2"

  if [ ! -x "$MLX_PYTHON" ]; then
    echo "MLX python 실행 파일이 없습니다: $MLX_PYTHON" >&2
    return 1
  fi

  if ! check_mlx_available; then
    echo "MLX 초기화 실패(금속 디바이스/런타임 문제). MLX 경로를 건너뜁니다." >&2
    return 1
  fi

  emit_progress 5
  emit_detail "파일 로드 중"
  echo "[1/3] 미디어 분석 중..."

  emit_progress 12
  emit_detail "모델 준비 중"
  echo "[2/3] 음성 전사 중... (engine=mlx, model=$MLX_MODEL_REPO, lang=$TRANSCRIBE_LANGUAGE)"
  HF_HUB_DISABLE_PROGRESS_BARS=1 TQDM_DISABLE=1 "$MLX_PYTHON" - <<'PY' "$input" "$out_md" "$MLX_MODEL_REPO" "$TRANSCRIBE_LANGUAGE"
import sys
import threading
import time
import mlx_whisper

inp, out_md, model_repo, language_arg = sys.argv[1:5]
lang = (language_arg or "").strip().lower()

print("__PROGRESS__:20", flush=True)
progress_state = {"pct": 20}
progress_lock = threading.Lock()
detail_state = {"value": "오디오 디코딩 중"}
detail_lock = threading.Lock()

kwargs = {
    "path_or_hf_repo": model_repo,
    "condition_on_previous_text": False,
    "verbose": None,
}
if lang and lang not in {"auto", "detect"}:
    kwargs["language"] = lang

stop_hb = threading.Event()

def emit_progress(pct: int) -> None:
    pct = max(20, min(99, int(pct)))
    with progress_lock:
        if pct > progress_state["pct"]:
            progress_state["pct"] = pct
        value = progress_state["pct"]
    print(f"__PROGRESS__:{value}", flush=True)

def emit_detail(message: str) -> None:
    text = (message or "").strip()
    if not text:
        return
    with detail_lock:
        if text == detail_state["value"]:
            return
        detail_state["value"] = text
    print(f"__DETAIL__:{text}", flush=True)

def heartbeat():
    started = time.monotonic()
    while not stop_hb.wait(1.0):
        elapsed = time.monotonic() - started
        with progress_lock:
            current = progress_state["pct"]
            if current < 60:
                step = 4
            elif current < 82:
                step = 2
            elif current < 94:
                step = 1
            else:
                step = 0
            if step > 0:
                progress_state["pct"] = min(94, current + step)
            value = progress_state["pct"]
        print(f"__PROGRESS__:{value}", flush=True)
        if elapsed < 2.0:
            emit_detail("모델 로딩 중")
        else:
            emit_detail("모델 추론 중")

hb = threading.Thread(target=heartbeat, daemon=True)
hb.start()
try:
    emit_detail("오디오 디코딩 중")
    result = mlx_whisper.transcribe(inp, **kwargs)
    emit_progress(96)
    emit_detail("후처리 중")
finally:
    stop_hb.set()
    hb.join(timeout=1.0)

segments = result.get("segments", [])

emit_detail("결과 저장 중")
with open(out_md, "w", encoding="utf-8") as f:
    f.write("# Transcript\n\n")
    for seg in segments:
        text = (seg.get("text") or "").strip()
        if text:
            f.write("- " + text + "\n")

print("__PROGRESS__:99", flush=True)
PY
}

run_cpp_single_cli() {
  local input="$1"
  local out_md="$2"
  local use_gpu="$3"
  local label="$4"

  if [ ! -x "$WHISPER_CLI" ]; then
    echo "whisper-cli 실행 파일이 없습니다: $WHISPER_CLI" >&2
    return 1
  fi
  if [ ! -f "$CPP_MODEL" ]; then
    echo "모델 파일을 찾을 수 없습니다: $CPP_MODEL" >&2
    return 1
  fi

  local stem tmp_dir tmp_wav tmp_txt tmp_log
  stem="$(basename "$input")"
  stem="${stem%.*}"
  tmp_dir="$(mktemp -d "/tmp/${stem}_cpp_XXXXXX")"
  tmp_wav="${tmp_dir}/audio.wav"
  tmp_txt="${tmp_dir}/segments.txt"
  tmp_log="${tmp_dir}/whisper.log"

  cleanup_tmp() {
    if [ -n "${tmp_dir:-}" ]; then
      rm -rf "$tmp_dir" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_tmp EXIT INT TERM

  emit_progress 5
  echo "[1/3] 오디오 추출 중..."
  ffmpeg -y -i "$input" -vn -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_wav" >/dev/null 2>&1

  local duration_ms
  duration_ms="$(ffprobe -v error -show_entries format=duration -of default=nk=1:nw=1 "$tmp_wav" 2>/dev/null | awk '{ printf "%d", $1 * 1000 }')"
  if [ -z "$duration_ms" ] || [ "$duration_ms" -le 0 ]; then
    duration_ms=1
  fi

  emit_progress 15
  emit_detail "전사 시작"
  echo "[2/3] 음성 전사 중... (engine=$label, model=$(basename "$CPP_MODEL"), lang=$TRANSCRIBE_LANGUAGE)"

  local last_progress=15
  local heartbeat_pid=""
  heartbeat() {
    while true; do
      sleep 20
      echo "__PROGRESS__:${last_progress}"
      echo "__DETAIL__:전사 진행 중"
    done
  }
  heartbeat &
  heartbeat_pid="$!"

  local -a cmd=("$WHISPER_CLI" "-m" "$CPP_MODEL" "-f" "$tmp_wav" "-t" "$CPP_THREADS")
  if [ "$use_gpu" != "true" ]; then
    cmd+=("-ng")
  fi
  if [ "$TRANSCRIBE_LANGUAGE" = "auto" ] || [ "$TRANSCRIBE_LANGUAGE" = "detect" ]; then
    cmd+=("-l" "auto")
  else
    cmd+=("-l" "$TRANSCRIBE_LANGUAGE")
  fi

  set +e
  "${cmd[@]}" 2>&1 | tee "$tmp_log" | while IFS= read -r line; do
    if [[ "$line" =~ ^\[([0-9]{2}:[0-9]{2}:[0-9]{2}[.,][0-9]{3})[[:space:]]+\-\-\>[[:space:]]+([0-9]{2}:[0-9]{2}:[0-9]{2}[.,][0-9]{3})\][[:space:]]*(.*)$ ]]; then
      local end_ts text end_ms pct raw_ts hh mm ss msec
      end_ts="${BASH_REMATCH[2]}"
      text="${BASH_REMATCH[3]}"
      raw_ts="${end_ts/,/.}"
      IFS=':.' read -r hh mm ss msec <<< "$raw_ts"
      end_ms=$((10#$hh * 3600000 + 10#$mm * 60000 + 10#$ss * 1000 + 10#$msec))
      pct=$((20 + (end_ms * 78 / duration_ms)))
      if [ "$pct" -gt 98 ]; then
        pct=98
      fi
      if [ "$pct" -gt "$last_progress" ]; then
        last_progress="$pct"
        echo "__PROGRESS__:${last_progress}"
      fi
      echo "__DETAIL__:전사 진행 중"
      text="${text#"${text%%[![:space:]]*}"}"
      text="${text%"${text##*[![:space:]]}"}"
      if [ -n "$text" ]; then
        printf '%s\n' "$text" >> "$tmp_txt"
      fi
    elif [[ "$line" == *"whisper_full_parallel"* ]] || [[ "$line" == *"system_info"* ]] || [[ "$line" == *"Core ML model loaded"* ]] || [[ "$line" == *"loading Core ML model"* ]]; then
      :
    elif [ -n "$line" ]; then
      echo "$line"
    fi
  done
  local rc="${PIPESTATUS[0]}"
  set -e

  if [ -n "$heartbeat_pid" ]; then
    kill "$heartbeat_pid" >/dev/null 2>&1 || true
    wait "$heartbeat_pid" 2>/dev/null || true
  fi

  if [ "$rc" -ne 0 ]; then
    echo "whisper.cpp 전사 실패 (exit=${rc})" >&2
    [ -f "$tmp_log" ] && tail -n 40 "$tmp_log" >&2 || true
    return "$rc"
  fi

  emit_progress 99
  emit_detail "결과 저장 중"
  {
    printf '# Transcript\n\n'
    if [ -f "$tmp_txt" ]; then
      while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue
        printf -- '- %s\n' "$line"
      done < "$tmp_txt"
    fi
  } > "$out_md"
  emit_progress 100
}

run_cpp_single() {
  local input="$1"
  local out_md="$2"
  local use_gpu="$3"
  local use_coreml="$4"
  local label="$5"

  if whisper_cli_available; then
    run_cpp_single_cli "$input" "$out_md" "$use_gpu" "$label"
    return $?
  fi

  require_cmd node

  if [ ! -f "$CPP_MODEL" ]; then
    echo "모델 파일을 찾을 수 없습니다: $CPP_MODEL" >&2
    return 1
  fi

  if [ ! -f "$CPP_CORE/dist/index.js" ]; then
    echo "whisper-cpp node core 모듈을 찾을 수 없습니다: $CPP_CORE" >&2
    return 1
  fi

  local stem tmp_wav
  stem="$(basename "$input")"
  stem="${stem%.*}"
  tmp_wav="$(mktemp "/tmp/${stem}_cpp_XXXXXX").wav"

  cleanup_tmp() {
    if [ -n "${tmp_wav:-}" ]; then
      rm -f "$tmp_wav" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_tmp EXIT INT TERM

  emit_progress 5
  echo "[1/3] 오디오 추출 중..."
  ffmpeg -y -i "$input" -vn -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_wav" >/dev/null 2>&1

  emit_progress 15
  echo "[2/3] 음성 전사 중... (engine=$label, lang=$TRANSCRIBE_LANGUAGE)"
  node - <<'JS' "$tmp_wav" "$CPP_MODEL" "$CPP_CORE" "$out_md" "$use_gpu" "$use_coreml" "$CPP_THREADS" "$TRANSCRIBE_LANGUAGE"
const fs = require("fs");
const { execSync } = require("child_process");
const [wav, model, corePath, outMd, useGpuArg, useCoremlArg, cppThreadsArg, languageArg] = process.argv.slice(2);
const { createWhisperContext, transcribeAsync } = require(corePath);

(async () => {
  const durationMs = Math.floor(Number(execSync(`ffprobe -v error -show_entries format=duration -of default=nk=1:nw=1 "${wav}"`).toString().trim()) * 1000);
  const chunkMs = 300000;
  const nThreads = Number(cppThreadsArg || "8") || 8;
  const lang = String(languageArg || "ko").trim().toLowerCase();
  const denom = Math.max(durationMs, 1);
  let lastPct = 15;

  console.log(`__PROGRESS__:${lastPct}`);
  const hb = setInterval(() => {
    console.log(`__PROGRESS__:${lastPct}`);
  }, 20000);

  const ctx = createWhisperContext({
    model,
    use_gpu: useGpuArg === "true",
    use_coreml: useCoremlArg === "true",
    no_prints: true,
  });

  const lines = [];

  try {
    for (let offset = 0; offset < durationMs; offset += chunkMs) {
      const d = Math.min(chunkMs, durationMs - offset);
      const req = {
        fname_inp: wav,
        no_context: true,
        split_on_word: true,
        beam_size: 1,
        temperature: 0,
        n_threads: nThreads,
        n_processors: 1,
        offset_ms: offset,
        duration_ms: d,
      };

      if (lang && lang !== "auto" && lang !== "detect") {
        req.language = lang;
      }

      const res = await transcribeAsync(ctx, req);

      for (const [, , txt] of res.segments) {
        const t = (txt || "").trim();
        if (!t) continue;
        lines.push(t);
      }

      const doneMs = Math.min(offset + d, durationMs);
      const pct = Math.min(98, 15 + Math.floor((doneMs / denom) * 83));
      if (pct > lastPct) {
        lastPct = pct;
        console.log(`__PROGRESS__:${pct}`);
      }
    }
  } finally {
    clearInterval(hb);
    ctx.free();
  }

  const mdBody = "# Transcript\n\n" + lines.map(x => `- ${x}`).join("\n");
  fs.writeFileSync(outMd, mdBody, "utf8");
  console.log("__PROGRESS__:99");
})();
JS
}

run_qwen_single() {
  local input="$1"
  local out_md="$2"

  if [ ! -x "$QWEN_PYTHON" ]; then
    echo "Qwen python 실행 파일이 없습니다: $QWEN_PYTHON" >&2
    return 1
  fi
  if ! "$QWEN_PYTHON" - <<'PY' >/dev/null 2>&1
import mlx_qwen3_asr
PY
  then
    echo "mlx_qwen3_asr 패키지가 현재 Qwen python 환경에 없습니다: $QWEN_PYTHON" >&2
    return 1
  fi
  if [[ "$QWEN_ASR_MODEL" == /* ]] && [ ! -d "$QWEN_ASR_MODEL" ]; then
    echo "Qwen ASR 모델 경로를 찾을 수 없습니다: $QWEN_ASR_MODEL" >&2
    return 1
  fi

  local stem tmp_wav
  stem="$(basename "$input")"
  stem="${stem%.*}"
  tmp_wav="$(mktemp "/tmp/${stem}_qwen_XXXXXX").wav"

  cleanup_tmp() {
    if [ -n "${tmp_wav:-}" ]; then
      rm -f "$tmp_wav" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_tmp EXIT INT TERM

  emit_progress 5
  echo "[1/3] 오디오 추출 중..."
  ffmpeg -y -i "$input" -vn -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_wav" >/dev/null 2>&1

  emit_progress 15
  echo "[2/3] 음성 전사 중... (engine=qwen, model=$QWEN_ASR_MODEL, lang=$TRANSCRIBE_LANGUAGE)"
  emit_detail "오디오 분할 준비 중"

  if ! HF_HUB_DISABLE_PROGRESS_BARS=1 TQDM_DISABLE=1 "$QWEN_PYTHON" - <<'PY' "$tmp_wav" "$out_md" "$QWEN_ASR_MODEL" "$TRANSCRIBE_LANGUAGE" "$QWEN_MAX_NEW_TOKENS" "$QWEN_HEARTBEAT_SEC" "$QWEN_CHUNK_SEC"
import sys
import threading
import mlx.core as mx
from mlx_qwen3_asr.audio import SAMPLE_RATE, load_audio_np
from mlx_qwen3_asr.chunking import split_audio_into_chunks
from mlx_qwen3_asr import transcribe

audio_path, out_md, model_path, lang, max_new_tokens, heartbeat_sec, chunk_sec = sys.argv[1:8]
max_new_tokens = int(max_new_tokens)
heartbeat_sec = max(1.0, float(heartbeat_sec))
chunk_sec = max(15.0, float(chunk_sec))
raw_lang = (lang or "").strip()
lang_key = raw_lang.lower()
if lang_key in {"", "auto", "detect"}:
    language = None
else:
    language = raw_lang

print("__PROGRESS__:20", flush=True)
stop_hb = threading.Event()
progress_state = {"pct": 20}
progress_lock = threading.Lock()
detail_state = {"value": "모델 준비 중"}
detail_lock = threading.Lock()

def emit_progress(pct: int) -> None:
    pct = max(20, min(99, int(pct)))
    with progress_lock:
        if pct > progress_state["pct"]:
            progress_state["pct"] = pct
        value = progress_state["pct"]
    print(f"__PROGRESS__:{value}", flush=True)

def emit_detail(message: str) -> None:
    text = (message or "").strip()
    if not text:
        return
    with detail_lock:
        if text == detail_state["value"]:
            return
        detail_state["value"] = text
    print(f"__DETAIL__:{text}", flush=True)

def heartbeat():
    while not stop_hb.wait(heartbeat_sec):
        with progress_lock:
            value = progress_state["pct"]
        print(f"__PROGRESS__:{value}", flush=True)
        with detail_lock:
            detail = detail_state["value"]
        print(f"__DETAIL__:{detail}", flush=True)

def clamp_ratio(value) -> float:
    try:
        ratio = float(value)
    except Exception:
        ratio = 0.0
    return min(max(ratio, 0.0), 1.0)

def overall_progress(chunk_idx: int, chunk_ratio: float, total_chunks: int) -> int:
    total_chunks = max(1, total_chunks)
    overall_ratio = (chunk_idx + clamp_ratio(chunk_ratio)) / total_chunks
    return 20 + int(overall_ratio * 78.0)

emit_detail("오디오 로드 중")
audio_np = load_audio_np(audio_path, sr=SAMPLE_RATE)
emit_detail("오디오 분할 중")
chunks = split_audio_into_chunks(audio_np, sr=SAMPLE_RATE, max_chunk_sec=chunk_sec)
if not chunks:
    chunks = [(audio_np, 0.0)]
chunk_total = len(chunks)
print(f"__DETAIL__:전사 청크 준비 완료 ({chunk_total}개)", flush=True)
emit_detail("모델 로딩 중")

def make_progress_callback(chunk_idx: int):
    def _callback(payload):
        emit_progress(overall_progress(chunk_idx, payload.get("progress", 0.0), chunk_total))
    return _callback

hb = threading.Thread(target=heartbeat, daemon=True)
hb.start()

texts = []
try:
    for chunk_idx, (chunk_audio, _offset_sec) in enumerate(chunks):
        emit_detail(f"전사 진행 중 ({chunk_idx + 1}/{chunk_total} 청크)")
        result = transcribe(
            (chunk_audio, SAMPLE_RATE),
            model=model_path,
            language=language,
            return_timestamps=False,
            max_new_tokens=max_new_tokens,
            dtype=mx.float16,
            verbose=False,
            on_progress=make_progress_callback(chunk_idx),
        )
        text = (result.text or "").strip() if result else ""
        if text:
            texts.append(text)
        emit_progress(overall_progress(chunk_idx + 1, 0.0, chunk_total))
finally:
    stop_hb.set()
    hb.join(timeout=1.0)

text = "\n".join(part for part in texts if part.strip()).strip()
if not text:
    text = "(인식 결과 없음)"

lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
if not lines:
    lines = [text]

print("__DETAIL__:결과 저장 중", flush=True)
with open(out_md, "w", encoding="utf-8") as f:
    f.write("# Transcript\n\n")
    for ln in lines:
        f.write(f"- {ln}\n")

print("__PROGRESS__:99", flush=True)
PY
  then
    echo "Qwen 로컬 전사 실패: model=$QWEN_ASR_MODEL" >&2
    return 1
  fi

  emit_progress 99
}

run_auto_single() {
  local input="$1"
  local out_md="$2"

  if run_mlx_single "$input" "$out_md"; then
    return 0
  fi

  echo "MLX 전사 실패, whisper.cpp(CPU) 경로로 재시도합니다."
  run_cpp_single "$input" "$out_md" "false" "false" "whisper.cpp,cpu"
}

run_single() {
  local selected_engine="$1"
  local input="$2"

  ensure_runtime_defaults
  require_cmd ffprobe

  if [ ! -f "$input" ]; then
    echo "입력 파일을 찾을 수 없습니다: $input" >&2
    return 1
  fi

  if ! has_audio_stream "$input"; then
    echo "오디오 스트림이 없는 파일입니다: $input" >&2
    return 1
  fi

  local base stem out_dir out_md
  local lang_tag
  base="$(basename "$input")"
  stem="${base%.*}"
  out_dir="$(dirname "$input")"
  if [ -n "$TRANSCRIBE_OUTPUT_DIR" ]; then
    out_dir="$TRANSCRIBE_OUTPUT_DIR"
    if ! mkdir -p "$out_dir"; then
      echo "출력 폴더를 만들 수 없습니다: $out_dir" >&2
      return 1
    fi
  fi
  lang_tag="$(printf '%s' "$TRANSCRIBE_LANGUAGE" | tr -cs '[:alnum:]_-' '_' | sed -e 's/^_//' -e 's/_$//')"
  if [ -z "$lang_tag" ]; then
    lang_tag="ko"
  fi
  if [ -n "$TRANSCRIBE_OUTPUT_DIR" ]; then
    CHOSEN_OUT_MD=""
    choose_output_paths "$out_dir" "$stem" "$lang_tag"
    out_md="$CHOSEN_OUT_MD"
  else
    out_md="${out_dir}/${stem}_transcript_${lang_tag}.md"
  fi

  emit_progress 1
  echo "[0/3] 작업 시작중..."

  case "$selected_engine" in
    hybrid)
      # Single file에서 hybrid는 auto와 동일하게 처리
      selected_engine="auto"
      ;;
  esac

  # If MLX is unavailable, proactively avoid repeated crashy MLX attempts.
  case "$selected_engine" in
    mlx|auto)
      if ! check_mlx_available; then
        if [ "$selected_engine" = "mlx" ]; then
          echo "MLX 사용 불가 상태입니다. mlx 모드에서는 CPU 폴백 없이 중단합니다." >&2
          return 1
        fi
        echo "MLX 사용 불가 상태라 engine=auto 를 engine=cpp 로 전환합니다."
        selected_engine="cpp"
      fi
      ;;
  esac

  case "$selected_engine" in
    mlx)
      run_mlx_single "$input" "$out_md"
      ;;
    qwen)
      run_qwen_single "$input" "$out_md"
      ;;
    cpp)
      run_cpp_single "$input" "$out_md" "false" "false" "whisper.cpp,cpu"
      ;;
    cpp_ane)
      run_cpp_single "$input" "$out_md" "true" "true" "$(cpp_gpu_runtime_label)"
      ;;
    auto)
      run_auto_single "$input" "$out_md"
      ;;
    *)
      echo "지원하지 않는 TRANSCRIBE_ENGINE 입니다: $selected_engine (hybrid|auto|mlx|qwen|cpp_ane|cpp)" >&2
      return 1
      ;;
  esac

  emit_progress 100
  echo "[3/3] 완료"
  echo "$out_md"
}

normalize_batch_engine_for_host() {
  case "$ENGINE" in
    hybrid)
      if ! check_mlx_available; then
        echo "MLX 사용 불가 상태라 hybrid에서 MLX 워커를 비활성화합니다."
        MLX_WORKERS=0
        if [ "$CPU_WORKERS" -eq 0 ] && [ "$ANE_WORKERS" -eq 0 ]; then
          if cpp_coreml_available; then
            ANE_WORKERS=1
          else
            CPU_WORKERS=1
          fi
        fi
      fi
      ;;
    mlx)
      if ! check_mlx_available; then
        echo "MLX 사용 불가 상태입니다. mlx 모드에서는 CPU 폴백 없이 중단합니다." >&2
        return 1
      fi
      ;;
    qwen)
      ;;
    auto)
      if ! check_mlx_available; then
        echo "MLX 사용 불가 상태라 engine=auto 를 engine=cpp 로 전환합니다."
        ENGINE="cpp"
        if [ "$CPU_WORKERS" -eq 0 ]; then
          CPU_WORKERS=1
        fi
      fi
      ;;
  esac

  return 0
}

apply_medium_queue_profile() {
  local input_count="$1"
  if [ "$ENGINE" != "hybrid" ]; then
    return 0
  fi

  if [ "$input_count" -ge 4 ] && [ "$input_count" -le 9 ]; then
    if [ "$USER_SET_MLX_WORKERS" -eq 0 ]; then
      MLX_WORKERS=2
    fi
    if whisper_cli_available; then
      if [ "$USER_SET_CPU_WORKERS" -eq 0 ]; then
        CPU_WORKERS=1
      fi
      if [ "$USER_SET_ANE_WORKERS" -eq 0 ]; then
        if cpp_coreml_available; then
          ANE_WORKERS=1
        else
          ANE_WORKERS=0
        fi
      fi
    fi
    if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
      local suggested=$((MLX_WORKERS + CPU_WORKERS + ANE_WORKERS))
      if [ "$suggested" -lt 2 ]; then
        suggested=2
      fi
      if [ "$suggested" -gt 4 ]; then
        suggested=4
      fi
      TRANSCRIBE_MAX_WORKERS="$suggested"
    fi
    echo "중간 배치 하이브리드 프로필 적용: mlx=${MLX_WORKERS}, cpu=${CPU_WORKERS}, ane=${ANE_WORKERS}, max=${TRANSCRIBE_MAX_WORKERS}"
  fi

  return 0
}

apply_whispercpp_queue_profile() {
  local input_count="$1"

  case "$ENGINE" in
    cpp_ane)
      if [ "$USER_SET_ANE_WORKERS" -eq 0 ]; then
        if [ "$input_count" -ge 2 ]; then
          ANE_WORKERS=2
        else
          ANE_WORKERS=1
        fi
      fi
      if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
        if [ "$input_count" -ge 2 ]; then
          TRANSCRIBE_MAX_WORKERS=2
        else
          TRANSCRIBE_MAX_WORKERS=1
        fi
      fi
      echo "whisper.cpp Metal/CoreML 프로필 적용: ane=${ANE_WORKERS}, max=${TRANSCRIBE_MAX_WORKERS}"
      ;;
    cpp)
      if [ "$USER_SET_CPU_WORKERS" -eq 0 ]; then
        if [ "$input_count" -ge 2 ]; then
          CPU_WORKERS=2
        else
          CPU_WORKERS=1
        fi
      fi
      if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
        if [ "$input_count" -ge 2 ]; then
          TRANSCRIBE_MAX_WORKERS=2
        else
          TRANSCRIBE_MAX_WORKERS=1
        fi
      fi
      echo "whisper.cpp CPU 프로필 적용: cpu=${CPU_WORKERS}, max=${TRANSCRIBE_MAX_WORKERS}"
      ;;
  esac

  return 0
}

apply_large_queue_profile() {
  local input_count="$1"
  if [ "$ENGINE" != "hybrid" ]; then
    return 0
  fi

  if [ "$input_count" -ge 20 ]; then
    if [ "$USER_SET_MLX_WORKERS" -eq 0 ]; then
      MLX_WORKERS=2
    fi
    if [ "$USER_SET_CPU_WORKERS" -eq 0 ]; then
      CPU_WORKERS=1
    fi
    if [ "$USER_SET_ANE_WORKERS" -eq 0 ]; then
      if cpp_coreml_available; then
        ANE_WORKERS=1
      else
        ANE_WORKERS=0
      fi
    fi
    if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
      TRANSCRIBE_MAX_WORKERS=4
    fi
    echo "대용량 대기열 안정화 프로필 적용: mlx=${MLX_WORKERS}, cpu=${CPU_WORKERS}, ane=${ANE_WORKERS}, max=${TRANSCRIBE_MAX_WORKERS}"
  elif [ "$input_count" -ge 10 ]; then
    if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
      TRANSCRIBE_MAX_WORKERS=5
    fi
  fi

  return 0
}

apply_small_queue_profile() {
  local input_count="$1"
  if [ "$ENGINE" != "hybrid" ]; then
    return 0
  fi

  # For very small batches, pure MLX is usually faster than mixing CPU/ANE workers.
  if [ "$input_count" -le 3 ]; then
    if [ "$USER_SET_CPU_WORKERS" -eq 0 ]; then
      CPU_WORKERS=0
    fi
    if [ "$USER_SET_ANE_WORKERS" -eq 0 ]; then
      ANE_WORKERS=0
    fi
    if [ "$USER_SET_MLX_WORKERS" -eq 0 ]; then
      if [ "$input_count" -le 1 ]; then
        MLX_WORKERS=1
      elif [ "$input_count" -eq 2 ]; then
        MLX_WORKERS=2
      else
        MLX_WORKERS=3
      fi
    fi
    if [ "$USER_SET_MAX_WORKERS" -eq 0 ]; then
      TRANSCRIBE_MAX_WORKERS="$MLX_WORKERS"
    fi
    echo "소량 배치 가속 프로필 적용: mlx=${MLX_WORKERS}, cpu=${CPU_WORKERS}, ane=${ANE_WORKERS}, max=${TRANSCRIBE_MAX_WORKERS}"
  fi

  return 0
}

main_batch() {
  if [ "$#" -lt 1 ]; then
    usage
    exit 1
  fi

  ensure_runtime_defaults
  require_cmd python3

  if [ ! -f "$SCHEDULER" ]; then
    echo "스케줄러 파일을 찾을 수 없습니다: $SCHEDULER" >&2
    exit 1
  fi

  local -a inputs=()
  while IFS= read -r -d '' item; do
    inputs+=("$item")
  done < <(expand_input_args "$@")

  if [ "${#inputs[@]}" -lt 1 ]; then
    usage
    exit 1
  fi

  apply_whispercpp_queue_profile "${#inputs[@]}"
  apply_medium_queue_profile "${#inputs[@]}"
  apply_small_queue_profile "${#inputs[@]}"
  apply_large_queue_profile "${#inputs[@]}"

  if ! normalize_batch_engine_for_host; then
    exit 1
  fi

  python3 "$SCHEDULER" \
    --script "$SCRIPT_PATH" \
    --engine "$ENGINE" \
    --mlx-workers "$MLX_WORKERS" \
    --cpu-workers "$CPU_WORKERS" \
    --ane-workers "$ANE_WORKERS" \
    --max-workers "$TRANSCRIBE_MAX_WORKERS" \
    --idle-timeout-sec "$TRANSCRIBE_IDLE_TIMEOUT_SEC" \
    --max-retries "$TRANSCRIBE_MAX_RETRIES" \
    --kill-grace-sec "$TRANSCRIBE_KILL_GRACE_SEC" \
    -- "${inputs[@]}"
}

if [ "${1:-}" = "--single" ]; then
  shift
  if [ "$#" -lt 2 ]; then
    usage
    exit 1
  fi
  engine_arg="$1"
  shift
  file_arg="$1"
  run_single "$engine_arg" "$file_arg"
  exit $?
fi

if [ "${1:-}" = "--doctor" ]; then
  print_doctor
  exit 0
fi

main_batch "$@"
