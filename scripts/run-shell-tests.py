#!/usr/bin/env python3
"""Run cchouse shell test suites in parallel while isolating shared M1 gate cleanups."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys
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
    "scripts/tests/test-m1-gate-hostile.sh",
    "scripts/tests/test-m1-gate-secrets.sh",
    "scripts/tests/test-m1-gate-timeout.sh",
    "scripts/tests/test-pre-commit-hook.sh",
    "scripts/tests/test-privacy-audit.sh",
    "scripts/tests/test-release-network.sh",
    "scripts/tests/test-release-readme.sh",
    "scripts/tests/test-release-review-evidence.sh",
    "scripts/tests/test-release-tier.sh",
    "scripts/tests/test-run-shell-tests.sh",
    "guest-image/tests/test-color-scheme.sh",
    "guest-image/tests/test-desktop-package.sh",
    "guest-image/tests/test-display-scale.sh",
    "guest-image/tests/test-guest-scripts.sh",
    "guest-image/tests/test-ime-bridge.sh",
    "guest-image/tests/test-initramfs-fsck.sh",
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
