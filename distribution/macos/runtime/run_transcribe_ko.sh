#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH="$0"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

PATH="${SCRIPT_DIR}/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
export PATH

if [ -f "${SCRIPT_DIR}/scripts/transcribe_scheduler.py" ]; then
  SCHEDULER="${SCRIPT_DIR}/scripts/transcribe_scheduler.py"
else
  SCHEDULER="${SCRIPT_DIR}/transcribe_scheduler.py"
fi

declare -a JOB_PATHS=()
declare -a JOB_NAMES=()
declare -a JOB_STATUS=()
declare -a JOB_PROGRESS=()
declare -a JOB_ENGINE=()
declare -a JOB_DETAIL=()
declare -a JOB_ELAPSED=()
declare -a JOB_PIDS=()
declare -a JOB_LOG_FILES=()
declare -a JOB_EXIT_FILES=()
declare -a JOB_LAST_LINES=()
declare -a JOB_OUTPUT_PATHS=()
declare -a JOB_START_SECS=()
declare -a JOB_ATTEMPTS=()
declare -a JOB_LAST_ACTIVITY_SECS=()
declare -a JOB_LAST_FAILURE_REASON=()
JOB_TOTAL=0
BATCH_TMP_DIR=""

ENGINE="${TRANSCRIBE_ENGINE:-cpp_ane}"
MLX_WORKERS="${MLX_WORKERS:-2}"
CPU_WORKERS="${CPU_WORKERS:-0}"
ANE_WORKERS="${ANE_WORKERS:-0}"
TRANSCRIBE_MAX_WORKERS_RAW="${TRANSCRIBE_MAX_WORKERS:-}"
TRANSCRIBE_MAX_WORKERS="${TRANSCRIBE_MAX_WORKERS_RAW:-2}"
TRANSCRIBE_IDLE_TIMEOUT_SEC="${TRANSCRIBE_IDLE_TIMEOUT_SEC:-900}"
TRANSCRIBE_MAX_RETRIES="${TRANSCRIBE_MAX_RETRIES:-1}"
TRANSCRIBE_KILL_GRACE_SEC="${TRANSCRIBE_KILL_GRACE_SEC:-8}"
TRANSCRIBE_OUTPUT_DIR="${TRANSCRIBE_OUTPUT_DIR:-}"
TRANSCRIBE_LANGUAGE="${TRANSCRIBE_LANGUAGE:-ko}"
default_cpp_threads() {
  local n=""
  n="$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || true)"
  if [ -z "$n" ]; then
    n="$(sysctl -n hw.physicalcpu 2>/dev/null || true)"
  fi
  if [ -z "$n" ]; then
    n="$(sysctl -n hw.logicalcpu 2>/dev/null || true)"
  fi
  if ! [[ "$n" =~ ^[0-9]+$ ]]; then
    n="8"
  fi
  if [ "$n" -gt 8 ]; then
    n="8"
  fi
  printf '%s\n' "$n"
}
CPP_THREADS="${CPP_THREADS:-$(default_cpp_threads)}"

WHISPER_CLI="${WHISPER_CLI:-${SCRIPT_DIR}/bin/whisper-cli}"
FFMPEG_BIN="${FFMPEG_BIN:-${SCRIPT_DIR}/bin/ffmpeg}"
FFPROBE_BIN="${FFPROBE_BIN:-${SCRIPT_DIR}/bin/ffprobe}"
WHISPER_MODEL_PATH="${WHISPER_MODEL_PATH:-}"

coreml_encoder_path_for_model() {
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

resolve_model_path() {
  local -a candidates=(
    "$WHISPER_MODEL_PATH"
    "${SCRIPT_DIR}/models/ggml-large-v3-turbo-q5_0.bin"
    "${SCRIPT_DIR}/models/ggml-large-v3-turbo-q4_0.bin"
    "${SCRIPT_DIR}/models/ggml-large-v3-turbo-q8_0.bin"
    "${SCRIPT_DIR}/models/ggml-large-v3-turbo.bin"
  )
  local candidate
  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

resolve_coreml_encoder() {
  local model_path="${1:-}"
  local candidate
  candidate="$(coreml_encoder_path_for_model "$model_path" || true)"
  if [ -n "$candidate" ] && [ -d "$candidate" ]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

cpp_runtime_label() {
  local selected_engine="${1:-cpp_ane}"
  if [ "$selected_engine" = "cpp" ]; then
    printf 'whisper.cpp,cpu\n'
    return 0
  fi

  local model_path="${WHISPER_MODEL_PATH:-}"
  if [ -z "$model_path" ]; then
    model_path="$(resolve_model_path || true)"
  fi
  if [ -n "$model_path" ] && [ -d "$(resolve_coreml_encoder "$model_path" || true)" ]; then
    printf 'whisper.cpp,coreml+metal\n'
  else
    printf 'whisper.cpp,metal\n'
  fi
}

usage() {
  cat <<'EOF'
사용법:
  환경 진단:
    run_transcribe_ko.sh --doctor

  단일 파일:
    run_transcribe_ko.sh "/absolute/path/to/media"

  다중 파일:
    run_transcribe_ko.sh "/path/a.mp3" "/path/b.mp4" ...

이 배포판은 번들 내부 whisper.cpp + ffmpeg + 모델을 사용합니다.
EOF
}

require_file() {
  local path="$1"
  if [ ! -e "$path" ]; then
    echo "필수 파일을 찾을 수 없습니다: $path" >&2
    exit 1
  fi
}

require_cmd() {
  local path="$1"
  if [ ! -x "$path" ]; then
    echo "필수 실행 파일이 없습니다: $path" >&2
    exit 1
  fi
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

json_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

emit_event() {
  local type="$1"
  local payload="${2:-}"
  printf '__EVENT__ {"type":"%s"%s}\n' "$type" "$payload"
}

emit_batch_started_event() {
  local items="" idx comma=""
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    items+="${comma}{\"idx\":${idx},\"path\":\"$(json_escape "${JOB_PATHS[$idx]}")\",\"name\":\"$(json_escape "${JOB_NAMES[$idx]}")\",\"status\":\"${JOB_STATUS[$idx]}\",\"progress\":${JOB_PROGRESS[$idx]},\"engine\":\"$(json_escape "${JOB_ENGINE[$idx]}")\",\"detail\":\"$(json_escape "${JOB_DETAIL[$idx]}")\"}"
    comma=","
  done
  emit_event "batch_started" ",\"files\":[${items}]"
}

emit_progress_snapshot() {
  local items="" idx comma=""
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    items+="${comma}{\"idx\":${idx},\"name\":\"$(json_escape "${JOB_NAMES[$idx]}")\",\"status\":\"${JOB_STATUS[$idx]}\",\"progress\":${JOB_PROGRESS[$idx]},\"engine\":\"$(json_escape "${JOB_ENGINE[$idx]}")\",\"elapsed\":${JOB_ELAPSED[$idx]},\"detail\":\"$(json_escape "${JOB_DETAIL[$idx]}")\"}"
    comma=","
  done
  emit_event "progress" ",\"items\":[${items}]"
}

emit_elapsed_snapshot() {
  local items="" idx comma=""
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    if [ "${JOB_STATUS[$idx]}" != "R" ]; then
      continue
    fi
    items+="${comma}{\"idx\":${idx},\"elapsed\":${JOB_ELAPSED[$idx]}}"
    comma=","
  done
  [ -n "$items" ] || return 0
  emit_event "elapsed" ",\"items\":[${items}]"
}

emit_progress() {
  local p="${1:-0}"
  if ! [[ "$p" =~ ^[0-9]+$ ]]; then
    return
  fi
  [ "$p" -lt 0 ] && p=0
  [ "$p" -gt 100 ] && p=100
  echo "__PROGRESS__:${p}"
}

emit_detail() {
  local msg="${1:-}"
  [ -n "$msg" ] || return 0
  echo "__DETAIL__:${msg}"
}

has_audio_stream() {
  local input="$1"
  local probe
  probe="$("$FFPROBE_BIN" -v error -select_streams a -show_entries stream=index -of csv=p=0 "$input" 2>/dev/null || true)"
  [ -n "$probe" ]
}

parse_stage_from_line() {
  local line="${1:-}"
  if [[ "$line" =~ ^__DETAIL__:(.*)$ ]]; then
    local detail="${BASH_REMATCH[1]}"
    [ -n "$detail" ] && printf '%s\n' "$detail"
    return 0
  fi

  case "$line" in
    *"[0/3]"*)
      printf '작업 시작중\n'
      ;;
    *"[1/3]"*)
      printf '오디오 추출 중\n'
      ;;
    *"[2/3]"*)
      printf '전사 시작\n'
      ;;
    *"[3/3]"*)
      printf '결과 저장 중\n'
      ;;
    *"MLX 초기화 실패"*|*"MLX 사용 불가"*)
      printf 'MLX 오류\n'
      ;;
    *)
      return 1
      ;;
  esac
}

count_jobs_by_status() {
  local target="$1"
  local idx count=0
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    if [ "${JOB_STATUS[$idx]}" = "$target" ]; then
      count=$((count + 1))
    fi
  done
  printf '%s\n' "$count"
}

current_batch_max_idle() {
  local idx now_sec ref idle max_idle=0
  now_sec="$(date +%s)"
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    if [ "${JOB_STATUS[$idx]}" != "R" ]; then
      continue
    fi
    ref="${JOB_LAST_ACTIVITY_SECS[$idx]:-${JOB_START_SECS[$idx]:-$now_sec}}"
    if ! [[ "$ref" =~ ^[0-9]+$ ]]; then
      ref="$now_sec"
    fi
    idle=$(( now_sec - ref ))
    if [ "$idle" -gt "$max_idle" ]; then
      max_idle="$idle"
    fi
  done
  printf '%s\n' "$max_idle"
}

emit_heartbeat_event() {
  emit_event "heartbeat" ",\"running\":$(count_jobs_by_status "R"),\"queued\":$(count_jobs_by_status "Q"),\"done\":$(count_jobs_by_status "D"),\"failed\":$(count_jobs_by_status "F"),\"max_idle_sec\":$(current_batch_max_idle)"
}

default_batch_workers_for_engine() {
  case "${1:-cpp_ane}" in
    cpp)
      printf '1\n'
      ;;
    *)
      printf '2\n'
      ;;
  esac
}

resolve_batch_workers() {
  local total="${1:-1}"
  local engine="${2:-cpp_ane}"
  local requested="${TRANSCRIBE_MAX_WORKERS_RAW}"

  if ! [[ "$total" =~ ^[0-9]+$ ]] || [ "$total" -lt 1 ]; then
    printf '1\n'
    return 0
  fi

  if [ -z "$requested" ]; then
    requested="$(default_batch_workers_for_engine "$engine")"
  fi
  if ! [[ "$requested" =~ ^[0-9]+$ ]] || [ "$requested" -lt 1 ]; then
    requested="1"
  fi
  if [ "$requested" -gt "$total" ]; then
    requested="$total"
  fi
  printf '%s\n' "$requested"
}

cleanup_batch_runtime() {
  local idx pid
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    pid="${JOB_PIDS[$idx]:-}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" >/dev/null 2>&1 || true
    fi
  done

  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    pid="${JOB_PIDS[$idx]:-}"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      wait "$pid" 2>/dev/null || true
    fi
  done

  if [ -n "$BATCH_TMP_DIR" ] && [ -d "$BATCH_TMP_DIR" ]; then
    rm -rf "$BATCH_TMP_DIR" >/dev/null 2>&1 || true
  fi
}

terminate_job_process_tree() {
  local pid="${1:-}"
  local grace="${2:-$TRANSCRIBE_KILL_GRACE_SEC}"
  local deadline now_sec
  [ -n "$pid" ] || return 0
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0

  if ! [[ "$grace" =~ ^[0-9]+$ ]] || [ "$grace" -lt 0 ]; then
    grace="$TRANSCRIBE_KILL_GRACE_SEC"
  fi

  pkill -TERM -P "$pid" >/dev/null 2>&1 || true
  kill "$pid" >/dev/null 2>&1 || true

  deadline=$(( $(date +%s) + grace ))
  while true; do
    if ! kill -0 "$pid" 2>/dev/null && ! pgrep -P "$pid" >/dev/null 2>&1; then
      return 0
    fi
    now_sec="$(date +%s)"
    if [ "$now_sec" -ge "$deadline" ]; then
      break
    fi
    sleep 0.2
  done

  pkill -KILL -P "$pid" >/dev/null 2>&1 || true
  kill -KILL "$pid" >/dev/null 2>&1 || true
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

print_doctor() {
  local resolved_model=""
  local resolved_coreml=""
  resolved_model="$(resolve_model_path || true)"
  resolved_coreml="$(resolve_coreml_encoder "$resolved_model" || true)"
  echo "doctor: script=${SCRIPT_PATH}"
  echo "doctor: script_dir=${SCRIPT_DIR}"
  echo "doctor: PATH=${PATH}"
  echo "doctor: whisper_cli=${WHISPER_CLI}"
  echo "doctor: ffmpeg=${FFMPEG_BIN}"
  echo "doctor: ffprobe=${FFPROBE_BIN}"
  echo "doctor: model=${resolved_model:-MISSING}"
  echo "doctor: coreml_encoder=${resolved_coreml:-MISSING}"
  if [ -x "$WHISPER_CLI" ]; then
    echo "doctor: whisper_cli=OK"
  else
    echo "doctor: whisper_cli=MISSING"
  fi
  if [ -x "$FFMPEG_BIN" ]; then
    echo "doctor: ffmpeg=OK"
  else
    echo "doctor: ffmpeg=MISSING"
  fi
  if [ -x "$FFPROBE_BIN" ]; then
    echo "doctor: ffprobe=OK"
  else
    echo "doctor: ffprobe=MISSING"
  fi
  if [ -n "$resolved_model" ] && [ -f "$resolved_model" ]; then
    echo "doctor: model=OK"
  else
    echo "doctor: model=MISSING"
  fi
}

format_segments_to_md() {
  local src_txt="$1"
  local out_md="$2"

  {
    printf '# Transcript\n\n'
    while IFS= read -r line; do
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [ -n "$line" ] || continue
      printf -- '- %s\n' "$line"
    done < "$src_txt"
  } > "$out_md"
}

run_whisper_cpp() {
  local input="$1"
  local out_md="$2"
  local selected_engine="$3"

  local use_no_gpu="0"
  case "$selected_engine" in
    cpp)
      use_no_gpu="1"
      ;;
  esac

  local tmp_dir tmp_wav tmp_txt tmp_log
  tmp_dir="$(mktemp -d "/tmp/transcribe_media_XXXXXX")"
  tmp_wav="${tmp_dir}/audio.wav"
  tmp_txt="${tmp_dir}/segments.txt"
  tmp_log="${tmp_dir}/whisper.log"

  cleanup_tmp() {
    if [ -n "${tmp_dir:-}" ]; then
      rm -rf "$tmp_dir" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_tmp EXIT INT TERM

  emit_progress 1
  echo "[0/3] 작업 시작중..."

  emit_progress 5
  emit_detail "오디오 추출 중"
  echo "[1/3] 오디오 추출 중..."
  "$FFMPEG_BIN" -y -i "$input" -vn -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_wav" >/dev/null 2>&1

  local duration_ms
  duration_ms="$("$FFPROBE_BIN" -v error -show_entries format=duration -of default=nk=1:nw=1 "$tmp_wav" 2>/dev/null | awk '{ printf "%d", $1 * 1000 }')"
  if [ -z "$duration_ms" ] || [ "$duration_ms" -le 0 ]; then
    duration_ms=1
  fi

  emit_progress 15
  emit_detail "전사 시작"
  echo "[2/3] 음성 전사 중... (engine=$(cpp_runtime_label "$selected_engine"), model=$(basename "$WHISPER_MODEL_PATH"), lang=$TRANSCRIBE_LANGUAGE)"
  emit_detail "전사 진행 중"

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

  local -a cmd=("$WHISPER_CLI" "-m" "$WHISPER_MODEL_PATH" "-f" "$tmp_wav" "-t" "$CPP_THREADS")
  if [ "$use_no_gpu" = "1" ]; then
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
      text="${text#"${text%%[![:space:]]*}"}"
      text="${text%"${text##*[![:space:]]}"}"
      if [ -n "$text" ]; then
        printf '%s\n' "$text" >> "$tmp_txt"
      fi
    elif [[ "$line" == *"whisper_full_parallel"* ]] || [[ "$line" == *"system_info"* ]]; then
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
  echo "[3/3] 결과 저장 중..."
  format_segments_to_md "$tmp_txt" "$out_md"
  emit_progress 100
  echo "[3/3] 완료"
}

run_single() {
  local selected_engine="$1"
  local input="$2"
  WHISPER_MODEL_PATH="$(resolve_model_path || true)"

  require_cmd "$WHISPER_CLI"
  require_cmd "$FFMPEG_BIN"
  require_cmd "$FFPROBE_BIN"
  require_file "$WHISPER_MODEL_PATH"

  if [ ! -f "$input" ]; then
    echo "입력 파일을 찾을 수 없습니다: $input" >&2
    return 1
  fi
  if ! has_audio_stream "$input"; then
    echo "오디오 스트림이 없는 파일입니다: $input" >&2
    return 1
  fi

  local base stem out_dir out_md lang_tag
  base="$(basename "$input")"
  stem="${base%.*}"
  out_dir="$(dirname "$input")"
  if [ -n "$TRANSCRIBE_OUTPUT_DIR" ]; then
    out_dir="$TRANSCRIBE_OUTPUT_DIR"
    mkdir -p "$out_dir"
  fi
  lang_tag="$(printf '%s' "$TRANSCRIBE_LANGUAGE" | tr -cs '[:alnum:]_-' '_' | sed -e 's/^_//' -e 's/_$//')"
  [ -n "$lang_tag" ] || lang_tag="ko"
  if [ -n "$TRANSCRIBE_OUTPUT_DIR" ]; then
    CHOSEN_OUT_MD=""
    choose_output_paths "$out_dir" "$stem" "$lang_tag"
    out_md="$CHOSEN_OUT_MD"
  else
    out_md="${out_dir}/${stem}_transcript_${lang_tag}.md"
  fi

  case "$selected_engine" in
    hybrid|auto|mlx|cpp_ane|cpp)
      run_whisper_cpp "$input" "$out_md" "$selected_engine"
      ;;
    *)
      echo "지원하지 않는 엔진입니다: $selected_engine" >&2
      return 1
      ;;
  esac

  echo "$out_md"
}

start_background_job() {
  local idx="$1"
  local input="${JOB_PATHS[$idx]}"
  local start_sec log_file exit_file engine_label pid attempt

  start_sec="$(date +%s)"
  attempt="${JOB_ATTEMPTS[$idx]:-0}"
  JOB_ATTEMPTS[$idx]=$((attempt + 1))
  case "$ENGINE" in
    cpp)
      engine_label="whisper.cpp,cpu"
      ;;
    *)
      engine_label="$(cpp_runtime_label "$ENGINE")"
      ;;
  esac

  log_file="${BATCH_TMP_DIR}/job_${idx}.log"
  exit_file="${BATCH_TMP_DIR}/job_${idx}.exit"
  : > "$log_file"
  rm -f "$exit_file"

  JOB_STATUS[$idx]="R"
  JOB_PROGRESS[$idx]=1
  JOB_ENGINE[$idx]="$engine_label"
  JOB_DETAIL[$idx]="작업 시작중"
  JOB_ELAPSED[$idx]=0
  JOB_LAST_LINES[$idx]=0
  JOB_OUTPUT_PATHS[$idx]=""
  JOB_START_SECS[$idx]="$start_sec"
  JOB_LAST_ACTIVITY_SECS[$idx]="$start_sec"
  JOB_LAST_FAILURE_REASON[$idx]=""

  emit_event "job_started" ",\"idx\":${idx},\"total\":${JOB_TOTAL},\"path\":\"$(json_escape "$input")\",\"engine\":\"$(json_escape "$engine_label")\",\"detail\":\"$(json_escape "${JOB_DETAIL[$idx]}")\""

  (
    set +e
    "$SCRIPT_PATH" --single "$ENGINE" "$input" >"$log_file" 2>&1
    rc="$?"
    printf '%s\n' "$rc" > "$exit_file"
  ) &
  pid="$!"

  JOB_PIDS[$idx]="$pid"
  JOB_LOG_FILES[$idx]="$log_file"
  JOB_EXIT_FILES[$idx]="$exit_file"
}

CONSUME_JOB_DIRTY=0
consume_job_log() {
  local idx="$1"
  local log_file="${JOB_LOG_FILES[$idx]:-}"
  local total_lines start_line line progress detail stage now_sec current_progress saw_update=0

  CONSUME_JOB_DIRTY=0
  [ -f "$log_file" ] || return 0

  total_lines="$(wc -l < "$log_file" 2>/dev/null || printf '0')"
  if ! [[ "$total_lines" =~ ^[0-9]+$ ]]; then
    total_lines=0
  fi

  start_line=$(( ${JOB_LAST_LINES[$idx]:-0} + 1 ))
  if [ "$total_lines" -lt "$start_line" ]; then
    now_sec="$(date +%s)"
    JOB_ELAPSED[$idx]=$(( now_sec - ${JOB_START_SECS[$idx]:-$now_sec} ))
    return 0
  fi

  while IFS= read -r line; do
    if [[ "$line" =~ ^__PROGRESS__:([0-9]+)$ ]]; then
      progress="${BASH_REMATCH[1]}"
      current_progress="${JOB_PROGRESS[$idx]:-0}"
      if [ "$progress" -gt "$current_progress" ]; then
        JOB_PROGRESS[$idx]="$progress"
        CONSUME_JOB_DIRTY=1
      fi
      saw_update=1
      if [ "$progress" -ge 20 ] && { [ "${JOB_DETAIL[$idx]}" = "작업 시작중" ] || [ "${JOB_DETAIL[$idx]}" = "오디오 추출 중" ]; }; then
        JOB_DETAIL[$idx]="전사 진행 중"
        CONSUME_JOB_DIRTY=1
      fi
    elif [[ "$line" =~ ^__DETAIL__:(.*)$ ]]; then
      detail="${BASH_REMATCH[1]}"
      if [ -n "$detail" ] && [ "$detail" != "${JOB_DETAIL[$idx]}" ]; then
        JOB_DETAIL[$idx]="$detail"
        CONSUME_JOB_DIRTY=1
      fi
      saw_update=1
    elif [[ "$line" == /*.md ]]; then
      JOB_OUTPUT_PATHS[$idx]="$line"
      saw_update=1
    elif [ -n "$line" ]; then
      echo "$line"
      saw_update=1
      stage="$(parse_stage_from_line "$line" || true)"
      if [ -n "$stage" ] && [ "$stage" != "${JOB_DETAIL[$idx]}" ]; then
        JOB_DETAIL[$idx]="$stage"
        CONSUME_JOB_DIRTY=1
      fi
    fi
  done < <(sed -n "${start_line},${total_lines}p" "$log_file")

  JOB_LAST_LINES[$idx]="$total_lines"
  now_sec="$(date +%s)"
  JOB_ELAPSED[$idx]=$(( now_sec - ${JOB_START_SECS[$idx]:-$now_sec} ))
  if [ "$saw_update" -eq 1 ]; then
    JOB_LAST_ACTIVITY_SECS[$idx]="$now_sec"
  fi
}

FINALIZE_JOB_FINISHED=0
FINALIZE_JOB_RESTARTED=0
finalize_job_if_done() {
  local idx="$1"
  local exit_file="${JOB_EXIT_FILES[$idx]:-}"
  local pid="${JOB_PIDS[$idx]:-}"
  local rc now_sec attempt retry_reason retry_attempt

  FINALIZE_JOB_FINISHED=0
  FINALIZE_JOB_RESTARTED=0
  [ -n "$exit_file" ] || return 0
  if [ ! -f "$exit_file" ]; then
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
    printf '1\n' > "$exit_file"
  fi

  rc="$(tr -d '[:space:]' < "$exit_file" 2>/dev/null || printf '1')"
  if ! [[ "$rc" =~ ^-?[0-9]+$ ]]; then
    rc=1
  fi

  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    wait "$pid" 2>/dev/null || true
  fi

  attempt="${JOB_ATTEMPTS[$idx]:-1}"
  retry_reason="${JOB_LAST_FAILURE_REASON[$idx]:-}"
  if [ "$rc" -ne 0 ] && [ "$attempt" -le "$TRANSCRIBE_MAX_RETRIES" ]; then
    retry_attempt="$attempt"
    if [ -z "$retry_reason" ]; then
      retry_reason="exit=${rc}"
    fi
    JOB_STATUS[$idx]="R"
    JOB_DETAIL[$idx]="재시작 ${retry_attempt}/${TRANSCRIBE_MAX_RETRIES} (${retry_reason})"
    JOB_PROGRESS[$idx]="${JOB_PROGRESS[$idx]:-5}"
    if [ "${JOB_PROGRESS[$idx]}" -lt 5 ]; then
      JOB_PROGRESS[$idx]=5
    fi
    JOB_LAST_ACTIVITY_SECS[$idx]="$(date +%s)"
    emit_event "job_retry" ",\"idx\":${idx},\"path\":\"$(json_escape "${JOB_PATHS[$idx]}")\",\"name\":\"$(json_escape "${JOB_NAMES[$idx]}")\",\"from_engine\":\"$(json_escape "${JOB_ENGINE[$idx]}")\",\"to_engine\":\"$(json_escape "${JOB_ENGINE[$idx]}")\",\"attempt\":${retry_attempt},\"max_retries\":${TRANSCRIBE_MAX_RETRIES},\"reason\":\"$(json_escape "$retry_reason")\""
    rm -f "$exit_file"
    JOB_PIDS[$idx]=""
    JOB_EXIT_FILES[$idx]=""
    start_background_job "$idx"
    FINALIZE_JOB_RESTARTED=1
    return 0
  fi

  now_sec="$(date +%s)"
  JOB_ELAPSED[$idx]=$(( now_sec - ${JOB_START_SECS[$idx]:-$now_sec} ))
  if [ "$rc" -eq 0 ]; then
    JOB_STATUS[$idx]="D"
    JOB_PROGRESS[$idx]=100
    JOB_DETAIL[$idx]="완료"
  else
    JOB_STATUS[$idx]="F"
    if [ -z "${JOB_DETAIL[$idx]}" ] || [ "${JOB_DETAIL[$idx]}" = "작업 시작중" ] || [ "${JOB_DETAIL[$idx]}" = "전사 진행 중" ]; then
      JOB_DETAIL[$idx]="실패"
    fi
  fi

  emit_event "job_finished" ",\"idx\":${idx},\"ok\":$([ "$rc" -eq 0 ] && printf 'true' || printf 'false'),\"engine\":\"$(json_escape "${JOB_ENGINE[$idx]}")\",\"elapsed\":${JOB_ELAPSED[$idx]},\"detail\":\"$(json_escape "${JOB_DETAIL[$idx]}")\",\"output\":\"$(json_escape "${JOB_OUTPUT_PATHS[$idx]:-}")\""

  rm -f "$exit_file"
  JOB_PIDS[$idx]=""
  JOB_EXIT_FILES[$idx]=""
  JOB_LAST_FAILURE_REASON[$idx]=""
  FINALIZE_JOB_FINISHED=1
}

watchdog_job_if_idle() {
  local idx="$1"
  local pid="${JOB_PIDS[$idx]:-}"
  local exit_file="${JOB_EXIT_FILES[$idx]:-}"
  local now_sec ref idle

  [ "${JOB_STATUS[$idx]}" = "R" ] || return 0
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  if ! [[ "$TRANSCRIBE_IDLE_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || [ "$TRANSCRIBE_IDLE_TIMEOUT_SEC" -le 0 ]; then
    return 0
  fi

  now_sec="$(date +%s)"
  ref="${JOB_LAST_ACTIVITY_SECS[$idx]:-${JOB_START_SECS[$idx]:-$now_sec}}"
  if ! [[ "$ref" =~ ^[0-9]+$ ]]; then
    ref="$now_sec"
  fi
  idle=$(( now_sec - ref ))
  if [ "$idle" -lt "$TRANSCRIBE_IDLE_TIMEOUT_SEC" ]; then
    return 0
  fi

  JOB_LAST_FAILURE_REASON[$idx]="idle timeout ${idle}s"
  JOB_DETAIL[$idx]="무응답 ${idle}s - 중단"
  JOB_LAST_ACTIVITY_SECS[$idx]="$now_sec"
  terminate_job_process_tree "$pid" "$TRANSCRIBE_KILL_GRACE_SEC"
  if [ -n "$exit_file" ]; then
    printf '124\n' > "$exit_file"
  fi
}

main_batch() {
  if [ "$#" -lt 1 ]; then
    usage
    exit 1
  fi

  WHISPER_MODEL_PATH="$(resolve_model_path || true)"
  require_cmd "$WHISPER_CLI"
  require_cmd "$FFMPEG_BIN"
  require_cmd "$FFPROBE_BIN"
  require_file "$WHISPER_MODEL_PATH"

  local -a inputs=()
  while IFS= read -r -d '' item; do
    inputs+=("$item")
  done < <(expand_input_args "$@")

  if [ "${#inputs[@]}" -lt 1 ]; then
    usage
    exit 1
  fi

  local idx input
  local batch_workers next_idx dirty_snapshot last_progress_emit_sec last_elapsed_emit_sec last_heartbeat_sec now_sec
  JOB_TOTAL="${#inputs[@]}"

  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    input="${inputs[$((idx - 1))]}"
    JOB_PATHS[$idx]="$input"
    JOB_NAMES[$idx]="$(basename "$input")"
    JOB_STATUS[$idx]="Q"
    JOB_PROGRESS[$idx]=0
    JOB_ENGINE[$idx]=""
    JOB_DETAIL[$idx]="대기열 등록"
    JOB_ELAPSED[$idx]=0
    JOB_PIDS[$idx]=""
    JOB_LOG_FILES[$idx]=""
    JOB_EXIT_FILES[$idx]=""
    JOB_LAST_LINES[$idx]=0
    JOB_OUTPUT_PATHS[$idx]=""
    JOB_START_SECS[$idx]=0
    JOB_ATTEMPTS[$idx]=0
    JOB_LAST_ACTIVITY_SECS[$idx]=0
    JOB_LAST_FAILURE_REASON[$idx]=""
  done

  batch_workers="$(resolve_batch_workers "$JOB_TOTAL" "$ENGINE")"
  BATCH_TMP_DIR="$(mktemp -d "/tmp/transcribe_media_batch_XXXXXX")"
  trap cleanup_batch_runtime EXIT INT TERM

  emit_batch_started_event
  emit_progress_snapshot
  next_idx=1
  dirty_snapshot=0
  last_progress_emit_sec=0
  last_elapsed_emit_sec=0
  last_heartbeat_sec=0

  while true; do
    local running_count
    running_count="$(count_jobs_by_status "R")"

    while [ "$next_idx" -le "$JOB_TOTAL" ] && [ "$running_count" -lt "$batch_workers" ]; do
      start_background_job "$next_idx"
      next_idx=$((next_idx + 1))
      running_count=$((running_count + 1))
      dirty_snapshot=1
    done

    for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
      if [ "${JOB_STATUS[$idx]}" != "R" ]; then
        continue
      fi
      consume_job_log "$idx"
      if [ "$CONSUME_JOB_DIRTY" -eq 1 ]; then
        dirty_snapshot=1
      fi
      watchdog_job_if_idle "$idx"
      finalize_job_if_done "$idx"
      if [ "$FINALIZE_JOB_FINISHED" -eq 1 ]; then
        dirty_snapshot=1
      fi
      if [ "$FINALIZE_JOB_RESTARTED" -eq 1 ]; then
        dirty_snapshot=1
      fi
    done

    now_sec="$(date +%s)"
    if [ $((now_sec - last_elapsed_emit_sec)) -ge 3 ]; then
      emit_elapsed_snapshot
      last_elapsed_emit_sec="$now_sec"
    fi
    if [ "$dirty_snapshot" -eq 1 ] && [ "$now_sec" -ne "$last_progress_emit_sec" ]; then
      emit_progress_snapshot
      last_progress_emit_sec="$now_sec"
      dirty_snapshot=0
    fi
    if [ $((now_sec - last_heartbeat_sec)) -ge 15 ]; then
      emit_heartbeat_event
      last_heartbeat_sec="$now_sec"
    fi

    if [ "$next_idx" -gt "$JOB_TOTAL" ] && [ "$(count_jobs_by_status "R")" -eq 0 ]; then
      break
    fi

    sleep 0.5
  done

  emit_progress_snapshot

  local success=0 failed=0
  for ((idx = 1; idx <= JOB_TOTAL; idx++)); do
    case "${JOB_STATUS[$idx]}" in
      D) success=$((success + 1)) ;;
      F) failed=$((failed + 1)) ;;
    esac
  done
  emit_event "batch_finished" ",\"success\":${success},\"failed\":${failed}"

  trap - EXIT INT TERM
  cleanup_batch_runtime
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
