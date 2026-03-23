#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
WHISPER_CPP_DIR="${WHISPER_CPP_DIR:-${ROOT_DIR}/tmp/whisper.cpp-dist}"
WHISPER_BUILD_DIR="${WHISPER_BUILD_DIR:-${WHISPER_CPP_DIR}/build-macos-release}"
RUNTIME_SCRIPT_SRC="${RUNTIME_SCRIPT_SRC:-${ROOT_DIR}/distribution/macos/runtime/run_transcribe_ko.sh}"
SCHEDULER_SRC="${SCHEDULER_SRC:-${ROOT_DIR}/scripts/transcribe_scheduler.py}"
MODEL_NAME="${MODEL_NAME:-large-v3-turbo-q5_0}"
MODEL_DIR="${MODEL_DIR:-${ROOT_DIR}/distribution/assets/models}"
MODEL_SRC="${MODEL_SRC:-}"
COREML_MODEL_SRC="${COREML_MODEL_SRC:-}"
INCLUDE_COREML_MODEL="${INCLUDE_COREML_MODEL:-0}"
FFMPEG_SRC="${FFMPEG_SRC:-}"
FFPROBE_SRC="${FFPROBE_SRC:-}"

usage() {
  echo "usage: prepare_runtime.sh /absolute/path/to/runtime_root" >&2
  exit 1
}

realpath_py() {
  python3 - <<'PY' "$1"
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
}

resolve_tool_path() {
  local tool_name="$1"
  shift
  local candidate resolved

  for candidate in "$@"; do
    [ -n "$candidate" ] || continue
    if [[ "$candidate" == */* ]]; then
      if [ -x "$candidate" ]; then
        realpath_py "$candidate"
        return 0
      fi
      continue
    fi

    resolved="$(command -v "$candidate" 2>/dev/null || true)"
    if [ -n "$resolved" ]; then
      realpath_py "$resolved"
      return 0
    fi
  done

  for candidate in \
    "/opt/homebrew/bin/${tool_name}" \
    "/usr/local/bin/${tool_name}" \
    "/usr/bin/${tool_name}"
  do
    if [ -x "$candidate" ]; then
      realpath_py "$candidate"
      return 0
    fi
  done

  return 1
}

copy_with_realpath() {
  local src="$1"
  local dst="$2"
  cp -f "$(realpath_py "$src")" "$dst"
  chmod u+w "$dst"
}

copy_tree_with_realpath() {
  local src="$1"
  local dst="$2"
  rm -rf "$dst"
  cp -R "$(realpath_py "$src")" "$dst"
}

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

non_system_deps() {
  otool -L "$1" | awk 'NR > 1 {print $1}' | while IFS= read -r dep; do
    case "$dep" in
      /System/*|/usr/lib/*)
        ;;
      @loader_path/*|@executable_path/*|@rpath/*)
        ;;
      *)
        printf '%s\n' "$dep"
        ;;
    esac
  done
}

bundle_deps() {
  local bin_dir="$1"
  local lib_dir="$2"
  shift 2
  local queue=("$@")
  local item dep dep_real base dest_lib new_ref

  while [ "${#queue[@]}" -gt 0 ]; do
    item="${queue[0]}"
    queue=("${queue[@]:1}")

    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      dep_real="$(realpath_py "$dep")"
      base="$(basename "$dep_real")"
      dest_lib="${lib_dir}/${base}"
      if [ ! -f "$dest_lib" ]; then
        copy_with_realpath "$dep_real" "$dest_lib"
        if file "$dest_lib" | grep -q 'dylib'; then
          install_name_tool -id "@loader_path/${base}" "$dest_lib" || true
        fi
        queue+=("$dest_lib")
      fi

      if [[ "$item" == "${lib_dir}/"* ]]; then
        new_ref="@loader_path/${base}"
      else
        new_ref="@loader_path/lib/${base}"
      fi
      install_name_tool -change "$dep" "$new_ref" "$item" || true
    done < <(non_system_deps "$item")
  done
}

ad_hoc_sign_tree() {
  local root="$1"
  if ! command -v codesign >/dev/null 2>&1; then
    return 0
  fi

  local item
  while IFS= read -r item; do
    codesign --force --sign - "$item" >/dev/null 2>&1 || true
  done < <(find "$root" -type f \( -name '*.dylib' -o -name 'ffmpeg' -o -name 'ffprobe' -o -name 'whisper-cli' \) | sort)
}

whisper_cli_has_coreml_support() {
  local binary="$1"
  local linked_libs=""
  local embedded_strings=""

  [ -x "$binary" ] || return 1

  linked_libs="$(otool -L "$binary" 2>/dev/null || true)"
  case "$linked_libs" in
    *"/System/Library/Frameworks/CoreML.framework/"*)
      return 0
      ;;
  esac

  embedded_strings="$(strings "$binary" 2>/dev/null || true)"
  case "$embedded_strings" in
    *"loading Core ML model from"*)
      return 0
      ;;
  esac

  return 1
}

build_whisper_cli_if_needed() {
  if whisper_cli_has_coreml_support "${WHISPER_BUILD_DIR}/bin/whisper-cli"; then
    return 0
  fi

  if [ ! -d "$WHISPER_CPP_DIR" ]; then
    echo "whisper.cpp 소스가 없습니다: $WHISPER_CPP_DIR" >&2
    exit 1
  fi

  cmake -S "$WHISPER_CPP_DIR" -B "$WHISPER_BUILD_DIR" \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DWHISPER_COREML=1 \
    -DWHISPER_COREML_ALLOW_FALLBACK=ON \
    -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF

  local jobs="${WHISPER_BUILD_JOBS:-8}"
  if ! cmake --build "$WHISPER_BUILD_DIR" --target whisper-cli -j "$jobs" --config Release; then
    echo "whisper-cli 빌드 재시도: 병렬 빌드(-j ${jobs})에서 간헐적으로 링크 실패가 발생해 -j 1로 재시도합니다." >&2
    cmake --build "$WHISPER_BUILD_DIR" --target whisper-cli -j 1 --config Release
  fi
}

ensure_model() {
  local -a candidates=(
    "$MODEL_SRC"
    "${MODEL_DIR}/ggml-large-v3-turbo-q4_0.bin"
    "${MODEL_DIR}/ggml-large-v3-turbo-q5_0.bin"
    "${MODEL_DIR}/ggml-large-v3-turbo-q8_0.bin"
    "${MODEL_DIR}/ggml-${MODEL_NAME}.bin"
    "${ROOT_DIR}/dist/macos/Transcribe Media.app/Contents/Resources/models/ggml-large-v3-turbo-q4_0.bin"
    "${ROOT_DIR}/dist/macos/Transcribe Media.app/Contents/Resources/models/ggml-large-v3-turbo-q5_0.bin"
    "${HOME}/Library/Application Support/alt/models/whisper-cpp/ggml-large-v3-turbo-q4_0.bin"
    "${HOME}/Library/Application Support/alt/models/whisper-cpp/ggml-large-v3-turbo-q5_0.bin"
  )
  local candidate
  mkdir -p "$MODEL_DIR"
  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    if [ -f "$candidate" ]; then
      MODEL_SRC="$candidate"
      break
    fi
  done

  if [ -z "$MODEL_SRC" ]; then
    if [ ! -x "${WHISPER_CPP_DIR}/models/download-ggml-model.sh" ]; then
      echo "모델 다운로드 스크립트를 찾을 수 없습니다: ${WHISPER_CPP_DIR}/models/download-ggml-model.sh" >&2
      exit 1
    fi

    "${WHISPER_CPP_DIR}/models/download-ggml-model.sh" "$MODEL_NAME" "$MODEL_DIR"
    MODEL_SRC="${MODEL_DIR}/ggml-${MODEL_NAME}.bin"
  fi

  if [ -z "$MODEL_SRC" ] || [ ! -f "$MODEL_SRC" ]; then
    for candidate in \
      "${MODEL_DIR}/ggml-large-v3-turbo-q4_0.bin" \
      "${MODEL_DIR}/ggml-large-v3-turbo-q5_0.bin" \
      "${MODEL_DIR}/ggml-large-v3-turbo-q8_0.bin" \
      "${MODEL_DIR}/ggml-large-v3-turbo.bin"
    do
      if [ -f "$candidate" ]; then
        MODEL_SRC="$candidate"
        break
      fi
    done
  fi

  if [ "$INCLUDE_COREML_MODEL" = "1" ] && [ -z "$COREML_MODEL_SRC" ] && [ -n "$MODEL_SRC" ]; then
    local coreml_candidate
    coreml_candidate="$(coreml_encoder_path_for_model "$MODEL_SRC" || true)"
    if [ -n "$coreml_candidate" ] && [ -d "$coreml_candidate" ]; then
      COREML_MODEL_SRC="$coreml_candidate"
    fi
  fi
}

main() {
  [ "$#" -eq 1 ] || usage

  local runtime_root="$1"
  local bin_dir="${runtime_root}/bin"
  local lib_dir="${bin_dir}/lib"
  local models_dir="${runtime_root}/models"
  local scripts_dir="${runtime_root}/scripts"
  local ffmpeg_real=""
  local ffprobe_real=""

  build_whisper_cli_if_needed
  ensure_model

  ffmpeg_real="$(resolve_tool_path "ffmpeg" "$FFMPEG_SRC" "ffmpeg")" || {
    echo "ffmpeg 실행 파일을 찾지 못했습니다. FFMPEG_SRC를 지정하거나 ffmpeg를 PATH에 추가하세요." >&2
    exit 1
  }
  ffprobe_real="$(resolve_tool_path "ffprobe" "$FFPROBE_SRC" "ffprobe")" || {
    echo "ffprobe 실행 파일을 찾지 못했습니다. FFPROBE_SRC를 지정하거나 ffprobe를 PATH에 추가하세요." >&2
    exit 1
  }

  mkdir -p "$bin_dir" "$lib_dir" "$models_dir" "$scripts_dir"

  copy_with_realpath "$RUNTIME_SCRIPT_SRC" "${runtime_root}/run_transcribe_ko.sh"
  chmod +x "${runtime_root}/run_transcribe_ko.sh"
  copy_with_realpath "$SCHEDULER_SRC" "${scripts_dir}/transcribe_scheduler.py"
  copy_with_realpath "${WHISPER_BUILD_DIR}/bin/whisper-cli" "${bin_dir}/whisper-cli"
  copy_with_realpath "$ffmpeg_real" "${bin_dir}/ffmpeg"
  copy_with_realpath "$ffprobe_real" "${bin_dir}/ffprobe"
  copy_with_realpath "$MODEL_SRC" "${models_dir}/$(basename "$MODEL_SRC")"
  if [ "$INCLUDE_COREML_MODEL" = "1" ] && [ -n "$COREML_MODEL_SRC" ] && [ -d "$COREML_MODEL_SRC" ]; then
    copy_tree_with_realpath "$COREML_MODEL_SRC" "${models_dir}/$(basename "$COREML_MODEL_SRC")"
  fi

  bundle_deps "$bin_dir" "$lib_dir" \
    "${bin_dir}/ffmpeg" \
    "${bin_dir}/ffprobe"

  ad_hoc_sign_tree "$bin_dir"

  touch "${runtime_root}/standalone-runtime.txt"
}

main "$@"
