#!/usr/bin/env python3
import argparse
import json
import os
import queue
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

PROGRESS_PREFIX = "__PROGRESS__:"
EVENT_PREFIX = "__EVENT__ "
MAX_STDOUT_LINES = 120
MAX_STDERR_LINES = 220


@dataclass
class JobState:
    idx: int
    total: int
    path: str
    status: str = "Q"  # Q=queued, R=running, D=done, F=failed
    progress: int = 0
    engine: str = ""
    elapsed: float = 0.0
    detail: str = "대기열 등록"
    started_at: float = 0.0
    last_update: float = 0.0
    out_lines: List[str] = field(default_factory=list)
    err_lines: List[str] = field(default_factory=list)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Hybrid transcription scheduler")
    parser.add_argument("--script", required=True, help="Path to run_transcribe_ko.sh")
    parser.add_argument("--engine", default="hybrid", help="hybrid|mlx|qwen|cpp|cpp_ane|auto")
    parser.add_argument("--mlx-workers", type=int, default=3)
    parser.add_argument("--cpu-workers", type=int, default=2)
    parser.add_argument("--ane-workers", type=int, default=0)
    parser.add_argument(
        "--idle-timeout-sec",
        type=int,
        default=int(os.environ.get("TRANSCRIBE_IDLE_TIMEOUT_SEC", "300")),
        help="Kill and retry when no progress/detail update for N seconds (default: 300)",
    )
    parser.add_argument(
        "--max-retries",
        type=int,
        default=int(os.environ.get("TRANSCRIBE_MAX_RETRIES", "2")),
        help="Per-job retry count after failure/timeout (default: 2)",
    )
    parser.add_argument(
        "--kill-grace-sec",
        type=int,
        default=int(os.environ.get("TRANSCRIBE_KILL_GRACE_SEC", "8")),
        help="Grace period before SIGKILL after terminate (default: 8)",
    )
    parser.add_argument(
        "--max-workers",
        type=int,
        default=int(os.environ.get("TRANSCRIBE_MAX_WORKERS", "6")),
        help="Safety cap for total concurrent workers (default: 6)",
    )
    parser.add_argument("inputs", nargs="*", help="Input media files")
    return parser.parse_args()


def status_label(code: str) -> str:
    return {
        "Q": "대기",
        "R": "실행",
        "D": "완료",
        "F": "실패",
    }.get(code, code)


def short_name(path: str, max_len: int = 24) -> str:
    name = Path(path).name
    if len(name) <= max_len:
        return name
    head = max_len - 3
    if head < 5:
        return name[:max_len]
    return name[:head] + "..."


def choose_pools(engine: str, mlx_workers: int, cpu_workers: int, ane_workers: int):
    engine = engine.lower()
    if engine == "hybrid":
        pools = []
        if mlx_workers > 0:
            # auto worker: mlx 우선 + 실패 시 cpp fallback
            pools.append(("auto", mlx_workers))
        if cpu_workers > 0:
            pools.append(("cpp", cpu_workers))
        if ane_workers > 0:
            pools.append(("cpp_ane", ane_workers))
        return pools

    if engine == "mlx":
        return [("mlx", max(1, mlx_workers))]
    if engine == "qwen":
        return [("qwen", max(1, mlx_workers))]
    if engine == "cpp":
        return [("cpp", max(1, cpu_workers))]
    if engine == "cpp_ane":
        return [("cpp_ane", max(1, ane_workers if ane_workers > 0 else 1))]
    if engine == "auto":
        return [("auto", max(1, mlx_workers))]

    raise ValueError(f"Unsupported engine mode: {engine}")


def cap_pools(pools: List[Tuple[str, int]], max_workers: int) -> List[Tuple[str, int]]:
    if max_workers <= 0:
        return pools

    remain = max_workers
    capped: List[Tuple[str, int]] = []
    for engine, count in pools:
        if remain <= 0:
            break
        use = min(count, remain)
        if use > 0:
            capped.append((engine, use))
            remain -= use
    return capped


def append_capped(lines: List[str], line: str, limit: int):
    lines.append(line)
    if len(lines) > limit:
        del lines[: len(lines) - limit]


def parse_stage_from_line(line: str) -> Optional[str]:
    if line.startswith("__DETAIL__:"):
        detail = line.split(":", 1)[1].strip()
        return detail or None
    if "[0/3]" in line:
        return "작업 시작중"
    if "[1/3]" in line:
        return "오디오 추출 중"
    if "[2/3]" in line:
        return "전사 시작"
    if "[3/3]" in line:
        return "결과 저장 중"
    if "Fetching " in line or "snapshot_download" in line:
        return "모델 다운로드 중"
    if "HF Hub" in line and "token" in line.lower():
        return "모델 다운로드 준비 중"
    if "재시도" in line:
        return "재시도 중"
    if "MLX 초기화 실패" in line or "MLX 사용 불가" in line:
        return "MLX 오류"
    return None


def parse_progress(line: str):
    if not line.startswith(PROGRESS_PREFIX):
        return None
    raw = line[len(PROGRESS_PREFIX) :].strip()
    try:
        p = int(raw)
    except ValueError:
        return None
    return max(0, min(100, p))


def render_progress(states: Dict[int, JobState]) -> str:
    parts = []
    for i in sorted(states.keys()):
        s = states[i]
        engine = s.engine if s.engine else "-"
        shown_progress = s.progress
        if s.status == "R" and shown_progress == 0:
            shown_progress = 1
        detail = s.detail if s.detail else "-"
        parts.append(
            f"{i}){short_name(s.path)} {shown_progress:3d}% {status_label(s.status)} [{engine}]({detail})"
        )
    return "파일별 진행률 | " + " | ".join(parts)


def snapshot_states(states: Dict[int, JobState]):
    items = []
    for i in sorted(states.keys()):
        s = states[i]
        progress = s.progress
        if s.status == "R" and progress == 0:
            progress = 1
        items.append(
            {
                "idx": s.idx,
                "path": s.path,
                "name": Path(s.path).name,
                "status": s.status,
                "progress": progress,
                "engine": s.engine,
                "elapsed": round(s.elapsed, 3),
                "detail": s.detail,
            }
        )
    return items


def emit_event(event_type: str, payload: dict):
    msg = {"type": event_type, **payload}
    print(EVENT_PREFIX + json.dumps(msg, ensure_ascii=False), flush=True)


def monitor_progress(
    states: Dict[int, JobState],
    lock: threading.Lock,
    stop_event: threading.Event,
    json_mode: bool,
):
    last_line = ""
    last_json = ""
    last_heartbeat = 0.0
    last_elapsed_emit = 0.0
    while not stop_event.is_set():
        emit_line = None
        emit_progress_payload = None
        emit_heartbeat_payload = None
        emit_elapsed_payload = None

        with lock:
            now = time.time()
            for s in states.values():
                if s.status == "R" and s.started_at > 0:
                    s.elapsed = now - s.started_at

            line = render_progress(states)
            all_done = all(s.status in {"D", "F"} for s in states.values())

            if not json_mode and line != last_line:
                emit_line = line
                last_line = line

            if json_mode:
                items = snapshot_states(states)
                payload = {"items": items}
                diff_items = [{k: v for k, v in it.items() if k != "elapsed"} for it in items]
                cur = json.dumps(diff_items, ensure_ascii=False, sort_keys=True)
                if cur != last_json:
                    emit_progress_payload = payload
                    last_json = cur

                if now - last_elapsed_emit >= 3.0:
                    running_items = [
                        {"idx": s.idx, "elapsed": round(s.elapsed, 1)}
                        for s in states.values()
                        if s.status == "R"
                    ]
                    if running_items:
                        emit_elapsed_payload = {"items": running_items}
                    last_elapsed_emit = now

                if now - last_heartbeat >= 15.0:
                    running = sum(1 for s in states.values() if s.status == "R")
                    queued = sum(1 for s in states.values() if s.status == "Q")
                    done = sum(1 for s in states.values() if s.status == "D")
                    failed = sum(1 for s in states.values() if s.status == "F")
                    max_idle = 0.0
                    for s in states.values():
                        if s.status != "R":
                            continue
                        ref = s.last_update if s.last_update > 0 else s.started_at
                        if ref > 0:
                            max_idle = max(max_idle, now - ref)
                    emit_heartbeat_payload = {
                        "running": running,
                        "queued": queued,
                        "done": done,
                        "failed": failed,
                        "max_idle_sec": round(max_idle, 1),
                    }
                    last_heartbeat = now

        if emit_line is not None:
            print(emit_line)
        if emit_progress_payload is not None:
            emit_event("progress", emit_progress_payload)
        if emit_elapsed_payload is not None:
            emit_event("elapsed", emit_elapsed_payload)
        if emit_heartbeat_payload is not None:
            emit_event("heartbeat", emit_heartbeat_payload)

        if all_done:
            return
        time.sleep(1.0)


def worker(
    engine: str,
    script: str,
    task_q: "queue.Queue[Tuple[int, int, str]]",
    lock: threading.Lock,
    states: Dict[int, JobState],
    results: List[Tuple[str, str, int, float]],
    json_mode: bool,
    idle_timeout_sec: int,
    max_retries: int,
    kill_grace_sec: int,
):
    retry_mlx = os.environ.get("TRANSCRIBE_RETRY_MLX", "1") == "1"

    while True:
        try:
            idx, total, path = task_q.get_nowait()
        except queue.Empty:
            return

        st = states[idx]
        return_code = 1
        elapsed = 0.0
        final_engine = engine
        start_event_payload: Optional[dict] = None

        try:
            with lock:
                now = time.time()
                st.status = "R"
                st.engine = engine
                st.progress = max(st.progress, 1)
                st.detail = "작업 시작중"
                st.started_at = now
                st.last_update = now
                st.elapsed = 0.0
                if json_mode:
                    start_event_payload = {
                        "idx": st.idx,
                        "path": st.path,
                        "name": Path(st.path).name,
                        "engine": engine,
                        "detail": st.detail,
                    }
            if json_mode and start_event_payload is not None:
                emit_event("job_started", start_event_payload)

            def execute_once(run_engine: str) -> Tuple[int, float, bool, str]:
                with lock:
                    st.engine = run_engine
                    st.last_update = time.time()

                start = time.time()
                cmd = [script, "--single", run_engine, path]
                proc = subprocess.Popen(
                    cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    bufsize=1,
                )
                timed_out = False
                timeout_reason = ""

                def read_stderr():
                    if proc.stderr is None:
                        return
                    for raw in proc.stderr:
                        line = raw.rstrip("\n")
                        if not line:
                            continue
                        stage = parse_stage_from_line(line)
                        with lock:
                            append_capped(st.err_lines, line, MAX_STDERR_LINES)
                            if stage:
                                st.detail = stage
                            st.last_update = time.time()

                def read_stdout():
                    if proc.stdout is None:
                        return
                    for raw in proc.stdout:
                        line = raw.rstrip("\n")
                        if not line:
                            continue
                        p = parse_progress(line)
                        stage = parse_stage_from_line(line)
                        with lock:
                            if p is not None:
                                if p > st.progress:
                                    st.progress = p
                                if st.detail in {"작업 시작중", "오디오 추출 중"} and p >= 20:
                                    st.detail = "전사 진행 중"
                            else:
                                append_capped(st.out_lines, line, MAX_STDOUT_LINES)
                                if stage:
                                    st.detail = stage
                            st.last_update = time.time()

                out_thread = threading.Thread(target=read_stdout, daemon=True)
                err_thread = threading.Thread(target=read_stderr, daemon=True)
                out_thread.start()
                err_thread.start()

                while True:
                    rc = proc.poll()
                    if rc is not None:
                        break

                    if idle_timeout_sec > 0:
                        now = time.time()
                        with lock:
                            ref = st.last_update if st.last_update > 0 else (st.started_at or start)
                            idle = now - ref
                        if idle >= idle_timeout_sec:
                            timed_out = True
                            timeout_reason = f"idle timeout {int(idle)}s"
                            with lock:
                                st.detail = f"무응답 {int(idle)}s - 재시작"
                                append_capped(st.err_lines, f"watchdog: {timeout_reason}", MAX_STDERR_LINES)
                                st.last_update = now
                            try:
                                proc.terminate()
                            except Exception:
                                pass
                            try:
                                proc.wait(timeout=max(1, kill_grace_sec))
                            except Exception:
                                try:
                                    proc.kill()
                                except Exception:
                                    pass
                            break

                    time.sleep(0.5)

                if proc.poll() is None:
                    try:
                        proc.wait(timeout=max(1, kill_grace_sec))
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
                        try:
                            proc.wait(timeout=2.0)
                        except Exception:
                            pass

                out_thread.join(timeout=1.0)
                err_thread.join(timeout=1.0)
                elapsed_once = time.time() - start
                rc = proc.returncode if proc.returncode is not None else 124
                if timed_out and rc == 0:
                    rc = 124
                return rc, elapsed_once, timed_out, timeout_reason

            current_engine = engine
            attempts = 0
            while True:
                rc, elapsed_once, timed_out, timeout_reason = execute_once(current_engine)
                elapsed += elapsed_once
                return_code = rc
                final_engine = st.engine
                if rc == 0:
                    break

                if attempts >= max_retries:
                    with lock:
                        if timed_out:
                            st.detail = f"재시도 실패(무응답)"
                        else:
                            st.detail = "재시도 실패"
                        st.last_update = time.time()
                    break

                attempts += 1
                next_engine = current_engine
                if retry_mlx and current_engine not in {"mlx", "qwen"}:
                    next_engine = "mlx"

                retry_event_payload: Optional[dict] = None
                with lock:
                    reason = timeout_reason if timed_out and timeout_reason else f"exit={rc}"
                    st.detail = f"재시작 {attempts}/{max_retries} ({reason})"
                    st.progress = max(st.progress, 5)
                    st.last_update = time.time()
                    if json_mode:
                        retry_event_payload = {
                            "idx": st.idx,
                            "path": st.path,
                            "name": Path(st.path).name,
                            "from_engine": current_engine,
                            "to_engine": next_engine,
                            "attempt": attempts,
                            "max_retries": max_retries,
                            "reason": reason,
                        }
                if json_mode and retry_event_payload is not None:
                    emit_event("job_retry", retry_event_payload)
                current_engine = next_engine

        except Exception as exc:
            with lock:
                append_capped(st.err_lines, f"worker exception: {type(exc).__name__}: {exc}", MAX_STDERR_LINES)
                st.detail = f"오류({type(exc).__name__})"
                st.engine = final_engine
                st.last_update = time.time()
            return_code = 1
            elapsed = time.time() - st.started_at if st.started_at > 0 else elapsed

        finally:
            ok = return_code == 0
            status = "OK" if ok else "FAIL"
            finish_event_payload: Optional[dict] = None
            finish_stdout_tail: List[str] = []
            finish_stderr_tail: List[str] = []
            finish_engine = "-"
            finish_elapsed = elapsed

            with lock:
                st.elapsed = time.time() - st.started_at if st.started_at > 0 else elapsed
                st.status = "D" if ok else "F"
                if ok:
                    st.progress = 100
                    st.detail = "완료"
                elif st.detail in {"작업 시작중", "전사 진행 중"}:
                    st.detail = "실패"
                st.last_update = time.time()
                finish_engine = st.engine
                finish_elapsed = st.elapsed
                finish_stdout_tail = [line for line in st.out_lines if not line.startswith("__DETAIL__:")][-10:]
                finish_stderr_tail = st.err_lines[-30:]

                if json_mode:
                    finish_event_payload = {
                        "idx": st.idx,
                        "path": st.path,
                        "name": Path(st.path).name,
                        "engine": st.engine,
                        "ok": ok,
                        "exit_code": return_code,
                        "elapsed": round(st.elapsed, 3),
                        "detail": st.detail,
                        "stdout_tail": finish_stdout_tail,
                        "stderr_tail": finish_stderr_tail,
                    }
                else:
                    print(f"[{status}][{finish_engine}] ({idx}/{total}) {path} ({finish_elapsed:.1f}s)")
                    if finish_stdout_tail:
                        for line in finish_stdout_tail:
                            print(line)
                    if (not ok) and finish_stderr_tail:
                        for line in finish_stderr_tail:
                            print(line, file=sys.stderr)

            if json_mode and finish_event_payload is not None:
                emit_event("job_finished", finish_event_payload)

            results.append((path, finish_engine, return_code, finish_elapsed))
            task_q.task_done()


def main() -> int:
    args = parse_args()
    json_mode = os.environ.get("TRANSCRIBE_JSON_EVENTS", "0") == "1"

    script = str(Path(args.script).resolve())
    if not Path(script).exists():
        print(f"Scheduler error: script not found: {script}", file=sys.stderr)
        return 1

    inputs = [str(Path(p).expanduser()) for p in args.inputs]
    if not inputs:
        print("Scheduler error: no input files", file=sys.stderr)
        return 1

    # dedupe while preserving order
    seen = set()
    ordered_inputs = []
    for p in inputs:
        if p in seen:
            continue
        seen.add(p)
        ordered_inputs.append(p)

    missing = [p for p in ordered_inputs if not Path(p).exists()]
    if missing:
        for p in missing:
            print(f"입력 파일을 찾을 수 없습니다: {p}", file=sys.stderr)
        return 1

    try:
        pools = choose_pools(args.engine, args.mlx_workers, args.cpu_workers, args.ane_workers)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    original_total_workers = sum(n for _, n in pools)
    pools = cap_pools(pools, args.max_workers)
    capped_total_workers = sum(n for _, n in pools)

    if not pools:
        print("Scheduler error: no workers configured", file=sys.stderr)
        return 1

    total = len(ordered_inputs)
    task_q: "queue.Queue[Tuple[int, int, str]]" = queue.Queue()
    states: Dict[int, JobState] = {}

    for i, p in enumerate(ordered_inputs, start=1):
        task_q.put((i, total, p))
        states[i] = JobState(idx=i, total=total, path=p)

    if json_mode:
        emit_event(
            "batch_started",
            {
                "engine_mode": args.engine,
                "workers": [{"engine": e, "count": n} for e, n in pools],
                "worker_cap": args.max_workers,
                "idle_timeout_sec": args.idle_timeout_sec,
                "max_retries": args.max_retries,
                "files": snapshot_states(states),
            },
        )
    else:
        print("배치 시작")
        print(f"- engine mode: {args.engine}")
        print(f"- workers: {', '.join([f'{e}:{n}' for e, n in pools])}")
        print(f"- watchdog: idle_timeout={args.idle_timeout_sec}s, retries={args.max_retries}")
        if capped_total_workers < original_total_workers:
            print(f"- worker cap applied: {capped_total_workers}/{original_total_workers} (max={args.max_workers})")
        print(f"- files: {total}")
        print("- 표시 규칙:")
        print("  파일별 퍼센트이며, 파일 길이/엔진 속도에 따라 서로 다르게 올라갑니다.")
        print("  0=대기, 1~99=처리중, 100=완료")
        print("- 작업 목록:")
        for i in sorted(states.keys()):
            print(f"  {i}) {states[i].path}")

    lock = threading.Lock()
    threads = []
    results: List[Tuple[str, str, int, float]] = []

    stop_event = threading.Event()
    monitor = threading.Thread(
        target=monitor_progress,
        args=(states, lock, stop_event, json_mode),
        daemon=True,
    )
    monitor.start()

    for engine, worker_count in pools:
        for _ in range(worker_count):
            t = threading.Thread(
                target=worker,
                args=(
                    engine,
                    script,
                    task_q,
                    lock,
                    states,
                    results,
                    json_mode,
                    args.idle_timeout_sec,
                    args.max_retries,
                    args.kill_grace_sec,
                ),
                daemon=True,
            )
            t.start()
            threads.append(t)

    for t in threads:
        t.join()

    stop_event.set()
    monitor.join(timeout=2.0)

    incomplete_states = [s for s in states.values() if s.status not in {"D", "F"}]
    if incomplete_states:
        with lock:
            for s in incomplete_states:
                s.status = "F"
                s.detail = "중단됨(워커 비정상 종료)"
                s.elapsed = 0.0 if s.started_at <= 0 else (time.time() - s.started_at)
                if s.progress <= 0:
                    s.progress = 1
                results.append((s.path, s.engine or "-", 1, s.elapsed))

    failed = [r for r in results if r[2] != 0]
    ok_count = len([r for r in results if r[2] == 0])

    if json_mode:
        emit_event(
            "batch_finished",
            {
                "success": ok_count,
                "failed": len(failed),
                "failed_items": [
                    {"path": path, "engine": engine, "exit_code": code}
                    for path, engine, code, _ in failed
                ],
                "items": snapshot_states(states),
            },
        )
    else:
        print("배치 완료")
        print(f"- success: {ok_count}")
        print(f"- failed: {len(failed)}")

        if failed:
            print("실패 목록:")
            for path, engine, code, _ in failed:
                print(f"- [{engine}] exit={code} {path}")

    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())
