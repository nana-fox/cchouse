#!/usr/bin/env python3
"""Run cchouse shell test suites in parallel with deterministic output ordering."""

from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import subprocess
import sys
import time


HEAVY_TESTS = {
    "test-release.sh": 0,
    "test-install-sh.sh": 1,
}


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


def schedule_order(path: str) -> tuple[int, str]:
    name = Path(path).name
    return (HEAVY_TESTS.get(name, 2), path)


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

    ordered = sorted(paths, key=schedule_order)
    jobs = min(worker_count(), len(ordered))
    print(f"Running {len(ordered)} shell test(s) across {jobs} worker(s)", flush=True)

    results: list[tuple[str, int, float, str]] = []
    started_all = time.monotonic()
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(run_script, path): path for path in ordered}
        for future in as_completed(futures):
            path, code, elapsed, output = future.result()
            results.append((path, code, elapsed, output))
            status = "PASS" if code == 0 else f"FAIL({code})"
            print(f"=== {status} {path} ({elapsed:.1f}s) ===", flush=True)
            if output:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)

    failed = [item for item in results if item[1] != 0]
    total_elapsed = time.monotonic() - started_all
    print(
        f"Summary: {len(results) - len(failed)}/{len(results)} passed in {total_elapsed:.1f}s",
        flush=True,
    )
    if failed:
        for path, code, elapsed, _ in sorted(failed):
            print(f"FAILED: {path} (exit {code}, {elapsed:.1f}s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
