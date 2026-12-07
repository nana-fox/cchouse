#!/usr/bin/env python3
"""Run cchouse shell test suites in parallel while isolating shared M1 gate cleanups."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import subprocess
import sys
import threading
import time


HEAVY_TESTS = {
    "test-release.sh": 0,
    "test-install-sh.sh": 2,
}
M1_GATE_MARKERS = ("m1-gate.sh", "m1-gate-kit.py", "cch-m1-gate")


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


def run_script(path: str) -> tuple[str, int, float, str]:
    started = time.monotonic()
    proc = subprocess.run(
        ["bash", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    elapsed = time.monotonic() - started
    return path, proc.returncode, elapsed, proc.stdout


def run_lane(lane: list[str], print_lock: threading.Lock) -> list[tuple[str, int, float]]:
    results: list[tuple[str, int, float]] = []
    for path in lane:
        _, code, elapsed, output = run_script(path)
        results.append((path, code, elapsed))
        status = "PASS" if code == 0 else f"FAIL({code})"
        with print_lock:
            print(f"=== {status} {path} ({elapsed:.1f}s) ===", flush=True)
            if output:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)
    return results


def main(argv: list[str]) -> int:
    paths = [arg for arg in argv if arg]
    if not paths:
        print("usage: run-shell-tests.py <test.sh>...", file=sys.stderr)
        return 2

    missing = [path for path in paths if not os.path.isfile(path)]
    if missing:
        for path in missing:
            print(f"missing test script: {path}", file=sys.stderr)
        return 2

    lanes = build_lanes(paths)
    jobs = min(worker_count(), len(lanes))
    m1_count = sum(len(lane) for lane in lanes if len(lane) > 1 or is_m1_gate_test(lane[0]))
    print(
        f"Running {len(paths)} shell test(s) across {jobs} worker(s) "
        f"({m1_count} M1-gate cleanup test(s) serialized)",
        flush=True,
    )

    all_results: list[tuple[str, int, float]] = []
    print_lock = threading.Lock()
    started_all = time.monotonic()
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(run_lane, lane, print_lock) for lane in lanes]
        for future in as_completed(futures):
            all_results.extend(future.result())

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
