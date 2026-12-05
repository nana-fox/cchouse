#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# Exercise the real function without starting the gate or accessing its data.
timeout_function="$(awk '/^timeout_run\(\) \{/ {copy=1} copy {print} copy && /^\}$/ {exit}' \
  "$ROOT/scripts/m1-gate.sh")"
[ -n "$timeout_function" ]

python3 -I - "$timeout_function" <<'PY'
import os
import signal
import subprocess
import sys
import time


def kill_fixture_group(pid):
    # The test shell leads a private session. Orphaned watchdogs and the
    # monitored command still belong to its process group after it exits.
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        return False
    return True


def run_case(name, commands, *, stdout, status=0, stderr=None, limit=2, deadline=12):
    started = time.monotonic()
    child = subprocess.Popen(
        ["/bin/bash", "-c", "set -uo pipefail\n" + sys.argv[1] + "\n" + commands],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        output, errors = child.communicate(timeout=deadline)
        elapsed = time.monotonic() - started
    except subprocess.TimeoutExpired:
        raise SystemExit(f"FAIL: {name} did not complete within {deadline}s")
    finally:
        leaked = kill_fixture_group(child.pid)
        child.wait()

    if elapsed >= limit:
        raise SystemExit(f"FAIL: {name} took {elapsed:.3f}s (expected < {limit}s)")
    if leaked:
        raise SystemExit(f"FAIL: {name} left processes in its fixture group")
    if output != stdout or child.returncode != status or (stderr is not None and errors != stderr):
        raise SystemExit(
            f"FAIL: {name} returned {child.returncode}, stdout={output!r}, stderr={errors!r}"
        )
    print(f"PASS: {name} ({elapsed:.3f}s, status {child.returncode}, no residual processes)")


run_case(
    "command substitution",
    # Give the watcher time to start its timer before the short command exits.
    r"""
out=$(timeout_run 8 /bin/bash -c '/bin/sleep 0.1; printf "ok\n"') &&
  printf '%s\n' "$out"
""",
    stdout=b"ok\n",
)
run_case(
    "timeout terminates the child",
    r"""timeout_run 1 /bin/bash -c 'printf "started\n"; exec /bin/sleep 30'""",
    stdout=b"started\n",
    status=143,
    limit=3,
)
run_case("stdin passthrough", 'printf "hello\\n" | timeout_run 10 cat', stdout=b"hello\n")
run_case(
    "stderr passthrough and command exit status",
    r"""timeout_run 8 /bin/bash -c 'printf "child stderr\n" >&2; exit 7'""",
    stdout=b"",
    stderr=b"child stderr\n",
    status=7,
)
run_case(
    "200 immediate exits racing watchdog startup",
    r'''
for ((i = 0; i < 200; i++)); do
  out=$(timeout_run 30 printf 'ok\n') || exit "$?"
  [ "$out" = ok ] || exit 1
done
''',
    stdout=b"",
    limit=20,
    deadline=20,
)
PY
