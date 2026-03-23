# TranscribeGUI

Native macOS SwiftUI drag-and-drop frontend for Whisper transcription on macOS.
Packaged builds run as a standalone bundle with bundled `whisper.cpp`, `ffmpeg`, `ffprobe`, and a quantized Whisper model, so end users do not need to install Python or Homebrew first.

This repository now includes the GUI app, the local launcher script, the scheduler helper, and the macOS packaging scripts in one place so it can be published as a standalone project instead of depending on files outside the repo.

## Run

```bash
cd transcribe-gui
swift run
```

The development build auto-detects the repo-local `run_transcribe_ko.sh`.
The packaged app prefers its bundled runtime automatically.

If `swift build` fails with `ModuleCache ... Operation not permitted` in restricted environments, use `distribution/macos/build_app.sh` (it sets `CLANG_MODULE_CACHE_PATH` under the build directory and uses `--disable-sandbox`), or run:

```bash
CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache" swift build -c release --product TranscribeGUI --disable-sandbox
```

## Features

- Drag & drop multiple audio/video files
- Native per-file progress bars + total progress
- Whisper Large V3 Turbo fixed pipeline
- Language picker (`ko/auto/en/ja/zh/custom code`)
- Output directory picker (custom folder or default source folder)
- JSON event integration from scheduler
- Clear status chips (`대기/실행/완료/실패`) and per-file engine tags
- Detailed stage text (`작업 시작중 -> 오디오 추출 중 -> 전사 시작 -> 완료`)
- Completed item cleanup button (`완료 항목 삭제`)
- macOS notification when batch finishes
- Responsive layout for narrow window widths
- Bundled-runtime detection so packaged builds do not require local MLX Python environments
- Portable path resolution for bundled runtime, Application Support runtime, and development runtime

## Dependency Status

- End-user runtime dependency issue: removed for packaged builds. The app bundle includes `whisper.cpp`, `ffmpeg`, `ffprobe`, the launcher script, the scheduler helper, and a bundled Whisper model.
- Repository dependency issue: removed for this repo layout. The files that were previously expected outside `transcribe-gui` are now included here.
- Build-time requirements still remain: Swift toolchain, `cmake`, and access to `ffmpeg`/`ffprobe` plus a `whisper.cpp` source/build path when preparing a fresh standalone runtime.

## Packaging

Build a standalone app bundle:

```bash
./distribution/macos/build_app.sh
```

Build a DMG:

```bash
./distribution/macos/build_dmg.sh
```

Build a PKG installer:

```bash
./distribution/macos/build_pkg.sh
```

## Runtime Notes

- Development mode uses the project runtime and now defaults to `whisper.cpp` Metal/CoreML (`cpp_ane`) because it benchmarked faster than the MLX path on this M4 Pro machine.
- Packaged mode prefers the bundled standalone runtime, the bundled `q5_0` Whisper model, and automatically runs up to 2 concurrent `whisper.cpp` jobs for multi-file batches.
- On this M4 Pro test machine, the fastest tested packaged path was bundled `whisper.cpp` Metal with the `q5_0` model. The optional CoreML encoder path worked, but it was slower than the Metal-only bundle in repeated runs, so CoreML bundling is left opt-in.
- Language defaults to `ko` and is sent via `TRANSCRIBE_LANGUAGE`.
- Selected output folder is sent via `TRANSCRIBE_OUTPUT_DIR`.
- Output files are generated as `<stem>_transcript_<lang>.md`.
- To bundle the optional CoreML encoder anyway, build with `INCLUDE_COREML_MODEL=1 ./distribution/macos/build_app.sh`.

## Build Notes

- `distribution/macos/build_app.sh` assumes this repository root is the project root.
- `distribution/macos/prepare_runtime.sh` will reuse an existing model under `distribution/assets/models` if present, or download one if needed.
- If `whisper.cpp` lives outside the repo, point packaging at it with `WHISPER_CPP_DIR=/absolute/path/to/whisper.cpp-dist`.
