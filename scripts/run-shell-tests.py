#!/usr/bin/env python3
"""Run cchouse shell test suites in parallel while isolating shared M1 gate cleanups."""

from __future__ import annotations

import argparse
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
import os
from pathlib import Path, PurePosixPath
import signal
import subprocess
import sys
import tempfile
import threading
import time


REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_TEST_DIRS = ("scripts/tests", "guest-image/tests")
VALID_LANES = ("all", "linux", "macos")
# Tests verified to run hermetically on ubuntu-latest without macOS-specific tools.
# Any test not listed here defaults to the macos lane so new tests are never silently skipped.
LINUX_LANE_TESTS = frozenset({
    "scripts/tests/test-ci-workflows.sh",
    "scripts/tests/test-m1-gate-doh.sh",
    "scripts/tests/test-m1-gate-secrets.sh",
    "scripts/tests/test-m1-gate-timeout.sh",
    "scripts/tests/test-pre-commit-hook.sh",
    "scripts/tests/test-privacy-audit.sh",
    "scripts/tests/test-release-network.sh",
    "scripts/tests/test-release-readme.sh",
    "scripts/tests/test-release-review-evidence.sh",
    "scripts/tests/test-release-test-skip.sh",
    "scripts/tests/test-release-tier.sh",
    "scripts/tests/test-run-shell-tests.sh",
    "guest-image/tests/test-color-scheme.sh",
    "guest-image/tests/test-desktop-package.sh",
    "guest-image/tests/test-display-scale.sh",
    "guest-image/tests/test-guest-scripts.sh",
    "guest-image/tests/test-ime-bridge.sh",
    "guest-image/tests/test-initramfs-fsck.sh",
    "guest-image/tests/test-soak-disk.sh",
})
HEAVY_TESTS = {
    "test-release.sh": 0,
    "test-install-sh.sh": 2,
}
M1_GATE_MARKERS = ("m1-gate.sh", "m1-gate-kit.py", "cch-m1-gate")


def normalize_repo_path(path: str, root: Path = REPO_ROOT) -> str:
    resolved_root = root.resolve()
    candidate = Path(path)
    if not candidate.is_absolute():
        candidate = (Path.cwd() / candidate).resolve()
    else:
        candidate = candidate.resolve()
    try:
        return candidate.relative_to(resolved_root).as_posix()
    except ValueError:
        return PurePosixPath(path).as_posix()


def lane_for_test(path: str, root: Path = REPO_ROOT) -> str:
    if normalize_repo_path(path, root) in LINUX_LANE_TESTS:
        return "linux"
    return "macos"


def discover_default_tests(root: Path = REPO_ROOT) -> list[str]:
    resolved_root = root.resolve()
    use_relative = Path.cwd().resolve() == resolved_root
    discovered: list[str] = []
    for rel_dir in DEFAULT_TEST_DIRS:
        directory = resolved_root / rel_dir
        if not directory.is_dir():
            continue
        for entry in sorted(directory.glob("test-*.sh")):
            if entry.is_file():
                discovered.append(
                    entry.relative_to(resolved_root).as_posix() if use_relative else str(entry)
                )
    return discovered


def filter_by_lane(paths: list[str], lane: str, root: Path = REPO_ROOT) -> list[str]:
    if lane == "all":
        return list(paths)
    return [path for path in paths if lane_for_test(path, root) == lane]


def worker_count() -> int:
    override = os.environ.get("CCH_SHELL_TEST_JOBS", "").strip()
    if override:
        try:
            count = int(override)
            if count >= 1:
                return count
        except ValueError:
            pass
    cpus = os.cpu_count() or 2
    return max(2, min(cpus, 4))


def is_m1_gate_test(path: str) -> bool:
    name = Path(path).name
    if name.startswith("test-m1-gate-") or name == "test-release-base-cache.sh":
        return True
    try:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return True
    return any(marker in text for marker in M1_GATE_MARKERS)


def build_lanes(paths: list[str]) -> list[list[str]]:
    """Group scripts sharing /tmp/cch-m1-gate.* cleanup scope into one serial lane."""
    m1_lane: list[str] = []
    standalone: list[str] = []
    for path in sorted(paths):
        if is_m1_gate_test(path):
            m1_lane.append(path)
        else:
            standalone.append(path)

    lanes: list[tuple[int, str, list[str]]] = []
    for path in standalone:
        priority = HEAVY_TESTS.get(Path(path).name, 3)
        lanes.append((priority, path, [path]))
    if m1_lane:
        lanes.append((1, m1_lane[0], m1_lane))
    lanes.sort(key=lambda item: (item[0], item[1]))
    return [lane for _, _, lane in lanes]


def _signal_proc_group(proc: subprocess.Popen[str], signum: int) -> None:
    try:
        os.killpg(proc.pid, signum)
    except OSError:
        pass


def _group_alive(proc: subprocess.Popen[str]) -> bool:
    # The leader can exit on SIGTERM while a child that ignores it lives on. Reap the leader, then ask the group.
    proc.poll()
    try:
        os.killpg(proc.pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass  # macOS reports EPERM while the last member is mid-exit.
    return True


def terminate_groups(procs: list[subprocess.Popen[str]], grace_seconds: float = 2.0) -> None:
    for proc in procs:
        _signal_proc_group(proc, signal.SIGTERM)
    deadline = time.monotonic() + grace_seconds
    while True:
        procs = [proc for proc in procs if _group_alive(proc)]
        if not procs or time.monotonic() >= deadline:
            break
        time.sleep(0.05)
    for proc in procs:
        _signal_proc_group(proc, signal.SIGKILL)


def terminate_active_procs(
    active_procs: set[subprocess.Popen[str]],
    proc_lock: threading.Lock,
) -> None:
    with proc_lock:
        procs = list(active_procs)
    terminate_groups(procs)


def run_script(
    path: str,
    cancel_event: threading.Event,
    active_procs: set[subprocess.Popen[str]],
    proc_lock: threading.Lock,
) -> tuple[str, int, float, str]:
    if cancel_event.is_set():
        return path, 143, 0.0, ""
    started = time.monotonic()
    # A file, not a pipe: a child that outlives the script must not hold up reading its output.
    with tempfile.TemporaryFile("a+", errors="replace") as log:
        proc = subprocess.Popen(
            ["bash", path],
            stdout=log,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        with proc_lock:
            active_procs.add(proc)
            should_abort = cancel_event.is_set()
        try:
            if should_abort:
                # Registered too late for the canceller's snapshot.
                terminate_groups([proc])
            proc.wait()
            # Cancelled or finished on its own, the script leaves none of its group behind.
            if _group_alive(proc):
                terminate_groups([proc])
        finally:
            with proc_lock:
                active_procs.discard(proc)
        log.seek(0)
        output = log.read()
    elapsed = time.monotonic() - started
    return path, proc.returncode, elapsed, output


def run_lane(
    lane: list[str],
    print_lock: threading.Lock,
    cancel_event: threading.Event,
    active_procs: set[subprocess.Popen[str]],
    proc_lock: threading.Lock,
    fail_fast: bool = False,
) -> list[tuple[str, int, float]]:
    results: list[tuple[str, int, float]] = []
    for path in lane:
        if cancel_event.is_set():
            break
        _, code, elapsed, output = run_script(path, cancel_event, active_procs, proc_lock)
        results.append((path, code, elapsed))
        status = "PASS" if code == 0 else f"FAIL({code})"
        with print_lock:
            print(f"=== {status} {path} ({elapsed:.1f}s) ===", flush=True)
            if output:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)
        if code != 0 and fail_fast and not cancel_event.is_set():
            cancel_event.set()
            terminate_active_procs(active_procs, proc_lock)
    return results


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="run-shell-tests.py",
        description=__doc__,
    )
    parser.add_argument(
        "--lane",
        choices=VALID_LANES,
        default=None,
        help="restrict execution to a lane (all, linux, or macos); defaults to all",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="print selected test scripts (sorted) without running them",
    )
    parser.add_argument(
        "--exclude",
        action="append",
        default=[],
        metavar="PATH",
        help="drop a selected test script (repo-relative); unknown paths are an error",
    )
    parser.add_argument(
        "--fail-fast",
        action="store_true",
        help="stop the remaining tests after the first failure",
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="test scripts to run (auto-discovered when --lane or --list is set)",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    lane = args.lane or "all"
    explicit_paths = [arg for arg in args.paths if arg]
    if explicit_paths:
        paths = explicit_paths
    elif args.lane is not None or args.list:
        paths = discover_default_tests()
        if not paths:
            print("no shell test scripts discovered", file=sys.stderr)
            return 2
    else:
        print("usage: run-shell-tests.py [--lane all|linux|macos] [--list] <test.sh>...", file=sys.stderr)
        return 2

    missing = [path for path in paths if not os.path.isfile(path)]
    if missing:
        for path in missing:
            print(f"missing test script: {path}", file=sys.stderr)
        return 2

    selected = filter_by_lane(paths, lane)
    excluded = {normalize_repo_path(path) for path in args.exclude}
    unknown = excluded - {normalize_repo_path(path) for path in selected}
    if unknown:
        for path in sorted(unknown):
            print(f"excluded test script not selected: {path}", file=sys.stderr)
        return 2
    selected = [path for path in selected if normalize_repo_path(path) not in excluded]
    if args.list:
        for path in sorted(selected):
            print(path)
        return 0

    if not selected:
        if not explicit_paths:
            print(f"no shell test scripts matched lane {lane!r}", file=sys.stderr)
            return 2
        print(f"Running 0 shell test(s) (lane: {lane})", flush=True)
        print("Summary: 0/0 passed in 0.0s", flush=True)
        return 0

    lanes = build_lanes(selected)
    jobs = min(worker_count(), len(lanes))
    m1_count = sum(len(group) for group in lanes if len(group) > 1 or is_m1_gate_test(group[0]))
    lane_note = "" if lane == "all" else f" [lane={lane}]"
    print(
        f"Running {len(selected)} shell test(s){lane_note} across {jobs} worker(s) "
        f"({m1_count} M1-gate cleanup test(s) serialized)",
        flush=True,
    )

    all_results: list[tuple[str, int, float]] = []
    print_lock = threading.Lock()
    proc_lock = threading.Lock()
    active_procs: set[subprocess.Popen[str]] = set()
    cancel_event = threading.Event()
    started_all = time.monotonic()

    received: list[int] = []

    def handle_signal(signum: int, _frame: object) -> None:
        # Only record it. Raising here can land inside threading's own locking and surface as another
        # exception, which would skip the cleanup below; taking a lock here could deadlock.
        received.append(signum)

    prev_sigterm = signal.signal(signal.SIGTERM, handle_signal)
    prev_sigint = signal.signal(signal.SIGINT, handle_signal)
    pool = ThreadPoolExecutor(max_workers=jobs)
    try:
        pending = {
            pool.submit(run_lane, group, print_lock, cancel_event, active_procs, proc_lock, args.fail_fast)
            for group in lanes
        }
        while pending and not received:
            # The timeout bounds how long a signal that arrives just before the wait goes unnoticed.
            done, pending = wait(pending, timeout=0.2, return_when=FIRST_COMPLETED)
            for future in done:
                all_results.extend(future.result())
        if received:
            cancel_event.set()
            # Ignore further termination signals while reaping child process groups.
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            terminate_active_procs(active_procs, proc_lock)
            pool.shutdown(wait=True, cancel_futures=True)
            print(f"Interrupted by signal {received[0]}; terminated active test process groups", file=sys.stderr, flush=True)
            return 128 + received[0]
    finally:
        pool.shutdown(wait=True, cancel_futures=True)
        signal.signal(signal.SIGTERM, prev_sigterm)
        signal.signal(signal.SIGINT, prev_sigint)

    failed = [item for item in all_results if item[1] != 0]
    total_elapsed = time.monotonic() - started_all
    print(
        f"Summary: {len(all_results) - len(failed)}/{len(all_results)} passed in {total_elapsed:.1f}s",
        flush=True,
    )
    if failed:
        for path, code, elapsed in sorted(failed):
            print(f"FAILED: {path} (exit {code}, {elapsed:.1f}s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
