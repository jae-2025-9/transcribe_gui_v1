## TranscribeGUI performance + packaging notes

### GUI runtime performance
- Output parsing happens on a dedicated queue; SwiftUI updates are coalesced to keep the UI responsive during verbose runs.
- Log UI updates are coalesced (~250ms).
- Job/progress updates are applied from a coalesced snapshot (~120ms) instead of mutating `jobs` on every `__EVENT__ progress` line, reducing main-thread diff work.

### Packaged runtime (standalone)
- `distribution/macos/runtime/run_transcribe_ko.sh` now throttles GUI JSON progress snapshots to ~1Hz and avoids emitting `__DETAIL__` on every segment line.
- `CPP_THREADS` default prefers physical cores (caps at 8) to avoid over-threading by default.

### macOS packaging scripts
- `distribution/macos/build_app.sh` always passes `swift build --disable-sandbox` and sets `CLANG_MODULE_CACHE_PATH` under the build directory for more reliable builds in restricted/sandboxed environments.
- Plain `swift build -c release` can fail in restricted environments if the default clang module cache path (`~/.cache/...`) is not writable; set `CLANG_MODULE_CACHE_PATH` to a writable directory (or just use `build_app.sh`).
- `distribution/macos/prepare_runtime.sh` accepts an already-staged `ggml-large-v3-turbo.bin` (and other `ggml-*.bin`) under `distribution/assets/models` so packaging does not require a model download.
- `distribution/macos/prepare_runtime.sh` retries the `whisper-cli` build with `-j 1` if a parallel build hits an intermittent link error (seen with Makefiles).
- `distribution/macos/build_dmg.sh` uses a `hdiutil makehybrid -> hdiutil convert` flow (no device attach), which works in sandbox/CI where `hdiutil create -srcfolder` can fail.

### Local validation logs
This run produced logs under `tmp/transcribe-gui-performance-7h/` (the `.codex/runs/...` directory is not writable in this environment):
- `tmp/transcribe-gui-performance-7h/swift-build-release-disable-sandbox.log`
- `tmp/transcribe-gui-performance-7h/build_app.log`
- `tmp/transcribe-gui-performance-7h/build_pkg.log`
- `tmp/transcribe-gui-performance-7h/build_dmg_v2.log`

Additional logs for this iteration:
- `tmp/transcribe-gui-performance-7h-r2/swift-build-release.log` (expected failure without `CLANG_MODULE_CACHE_PATH`)
- `tmp/transcribe-gui-performance-7h-r2/build_app_retry.log`
- `tmp/transcribe-gui-performance-7h-r2/build_pkg.log`
- `tmp/transcribe-gui-performance-7h-r2/build_dmg.log`
- `tmp/transcribe-gui-performance-7h-r2/toolchain-env.log`
