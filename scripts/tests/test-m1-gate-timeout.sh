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


REAP_GRACE_SECONDS = 0.25
REAP_POLL_INTERVAL_SECONDS = 0.01


def wait_for_group_exit(pid, *, grace=REAP_GRACE_SECONDS, interval=REAP_POLL_INTERVAL_SECONDS):
    # Wait briefly for PID 1 to finish reaping grandchildren that were already
    # SIGKILLed before the watchdog exited, avoiding false leak reports on
    # loaded Linux runners while still catching genuine leaks.
    deadline = time.monotonic() + grace
    while True:
        try:
            os.killpg(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            # On macOS (XNU), killpg(pid, 0) can transiently return EPERM while
            # the last member of the process group is mid-exit awaiting reap.
            pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(interval, remaining))


def kill_fixture_group(pid, *, grace=REAP_GRACE_SECONDS):
    # The test shell leads a private session. Orphaned watchdogs and the
    # monitored command still belong to its process group after it exits.
    if grace > 0 and wait_for_group_exit(pid, grace=grace):
        return False
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        return False
    return True


def run_fixture(name, commands, *, limit, deadline, expect_leak=False):
    started = time.monotonic()
    timed_out = False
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
        timed_out = True
        raise SystemExit(f"FAIL: {name} did not complete within {deadline}s")
    finally:
        leaked = kill_fixture_group(child.pid, grace=0 if timed_out else REAP_GRACE_SECONDS)
        child.wait()

    if elapsed >= limit:
        raise SystemExit(f"FAIL: {name} took {elapsed:.3f}s (expected < {limit}s)")
    if leaked != expect_leak:
        if expect_leak:
            raise SystemExit(f"FAIL: {name} did not detect an intentionally leaked process")
        raise SystemExit(f"FAIL: {name} left processes in its fixture group")
    if expect_leak and not wait_for_group_exit(child.pid, grace=1.0):
        raise SystemExit(f"FAIL: {name} did not clean up leaked process group")
    return output, errors, child.returncode, elapsed


def run_case(name, commands, *, stdout, status=0, stderr=None, limit=2, deadline=12):
    output, errors, returncode, elapsed = run_fixture(name, commands, limit=limit, deadline=deadline)
    if output != stdout or returncode != status or (stderr is not None and errors != stderr):
        raise SystemExit(
            f"FAIL: {name} returned {returncode}, stdout={output!r}, stderr={errors!r}"
        )
    print(f"PASS: {name} ({elapsed:.3f}s, status {returncode}, no residual processes)")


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

pipeline = r'''
export LC_ALL=C
TIMEFORMAT='%R'
for ((i = 0; i < 25; i++)); do
  { time n=$(timeout_run 3 printf 'a\nb\n' | wc -l | tr -d ' ') 2>&3; } 3>&2 2>&1 || exit "$?"
  if [ "$n" != 2 ]; then
    printf 'iteration %s returned %s instead of 2\n' "$((i + 1))" "$n" >&2
    exit 1
  fi
done
'''
max_elapsed = 0.0
for batch in range(1, 21):
    name = f"pipeline command substitution batch {batch}"
    # Check each process group before even its earliest 3s timer could expire.
    output, errors, returncode, _ = run_fixture(name, pipeline, limit=2.5, deadline=12)
    if returncode or errors:
        raise SystemExit(f"FAIL: {name} returned {returncode}, stderr={errors!r}")
    timings = [float(line) for line in output.splitlines()]
    if len(timings) != 25 or max(timings) >= 1.5:
        raise SystemExit(f"FAIL: {name} expected 25 timings under 1.5s, got {timings}")
    max_elapsed = max(max_elapsed, max(timings))
print(f"PASS: 500 pipeline command substitutions (max {max_elapsed:.3f}s, no residual processes)")

# Sanity-check that the reap grace window still catches genuinely leaked children.
run_fixture(
    "leak detector catches orphaned background process",
    r"""/bin/sleep 5 </dev/null >/dev/null 2>&1 &""",
    limit=2,
    deadline=5,
    expect_leak=True,
)
print("PASS: leak detector catches orphaned background process (caught and cleaned up)")
PY
