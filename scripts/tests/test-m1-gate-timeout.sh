#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# Exercise the real function without starting the gate or accessing its data.
timeout_function="$(awk '/^timeout_run\(\) \{/ {copy=1} copy {print} copy && /^\}$/ {exit}' \
  "$ROOT/scripts/m1-gate.sh")"
[ -n "$timeout_function" ]

python3 -I - "$timeout_function" <<'PY'
import contextlib
import io
import os
import signal
import subprocess
import sys
import tempfile
import time


REAP_GRACE_SECONDS = 3
REAP_POLL_INTERVAL_SECONDS = 0.01
SNAPSHOT_UNAVAILABLE = "process snapshot unavailable"
timeout_function = sys.argv[1]


def wait_for_group_exit(pid, *, grace=REAP_GRACE_SECONDS, interval=REAP_POLL_INTERVAL_SECONDS):
    # Wait briefly for PID 1 to finish reaping grandchildren that were already
    # SIGKILLed before the watchdog exited, avoiding false leak reports on
    # loaded runners. Every timer outlives its case limit by more than this
    # grace, so a genuinely leaked timer is still alive when it ends.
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


def session_members(sid):
    # timeout_run gives the command a process group of its own; only the session covers all of them.
    # A failing ps must fail the test: an empty answer would look like a clean result.
    try:
        listing = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,comm="], stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, errors="replace", timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"FAIL: {SNAPSHOT_UNAVAILABLE}: {error}")
    rows = [line.split(None, 4) for line in listing.splitlines()]
    if not any(row and row[0] == str(os.getpid()) for row in rows):
        raise SystemExit(f"FAIL: {SNAPSHOT_UNAVAILABLE}: ps did not list this test")
    members = []
    for row in rows:
        try:
            if len(row) == 5 and not row[3].startswith("Z") and os.getsid(int(row[0])) == sid:
                members.append((int(row[0]), int(row[1]), int(row[2]), os.path.basename(row[4])))
        except (ProcessLookupError, PermissionError):
            pass
    return members


def kill_fixture_session(sid, *, grace=REAP_GRACE_SECONDS):
    deadline = time.monotonic() + grace
    while True:
        members = session_members(sid)
        if not members:
            return False
        if time.monotonic() >= deadline:
            for pid, *_ in members:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            return True
        time.sleep(0.1)


def dump_fixture_group(pgid):
    # PPID preserves the tree, PGID includes reparented timers. Never request argv.
    print(f"Fixture {pgid} — PID PPID PGID STAT ELAPSED", file=sys.stderr, flush=True)
    try:
        rows = subprocess.check_output(
            ["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,etime="],
            stderr=subprocess.DEVNULL, timeout=2, text=True,
        )
    except (OSError, subprocess.SubprocessError):
        print(SNAPSHOT_UNAVAILABLE, file=sys.stderr, flush=True)
        return
    for row in rows.splitlines():
        fields = row.split()
        if len(fields) == 5 and fields[2] == str(pgid):
            print(*fields, file=sys.stderr, flush=True)


def run_fixture(name, commands, *, limit, deadline, expect_leak=False, function=sys.argv[1], preexec_fn=None):
    started = time.monotonic()
    timed_out = False
    child = subprocess.Popen(
        ["/bin/bash", "-c", "set -uo pipefail\n" + function + "\n" + commands],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
        preexec_fn=preexec_fn,
    )
    try:
        output, errors = child.communicate(timeout=deadline)
        elapsed = time.monotonic() - started
    except subprocess.TimeoutExpired:
        timed_out = True
        dump_fixture_group(child.pid)
        raise SystemExit(f"FAIL: {name} did not complete within {deadline}s")
    finally:
        grace = 0 if timed_out else REAP_GRACE_SECONDS
        leaked = kill_fixture_group(child.pid, grace=grace)
        child.wait()
        leaked = kill_fixture_session(child.pid, grace=grace) or leaked

    if elapsed >= limit:
        raise SystemExit(f"FAIL: {name} took {elapsed:.3f}s (expected < {limit}s)")
    if leaked != expect_leak:
        if expect_leak:
            raise SystemExit(f"FAIL: {name} did not detect an intentionally leaked process")
        raise SystemExit(f"FAIL: {name} left processes in its fixture group")
    if expect_leak and not wait_for_group_exit(child.pid, grace=1.0):
        raise SystemExit(f"FAIL: {name} did not clean up leaked process group")
    return output, errors, child.returncode, elapsed


def run_case(name, commands, *, stdout, status=0, stderr=None, limit=2, deadline=12, preexec_fn=None):
    output, errors, returncode, elapsed = run_fixture(name, commands, limit=limit, deadline=deadline, preexec_fn=preexec_fn)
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
    r"""timeout_run 3 /bin/bash -c 'printf "started\n"; exec /bin/sleep 30'""",
    stdout=b"started\n",
    status=124,
    limit=8,
)
run_case("stdin passthrough", 'printf "hello\\n" | timeout_run 10 cat', stdout=b"hello\n")
run_case(
    "stderr passthrough and command exit status",
    r"""timeout_run 8 /bin/bash -c 'printf "child stderr\n" >&2; exit 7'""",
    stdout=b"",
    stderr=b"child stderr\n",
    status=7,
)
run_case("missing command", "timeout_run 8 /nonexistent/command 2>/dev/null", stdout=b"", status=127)
run_case("command killed by a signal", "timeout_run 8 /bin/bash -c 'kill -KILL $$'", stdout=b"", status=137)
run_case(
    "environment reaches the command",
    r"""export KEPT=yes; unset PERL_BADLANG
timeout_run 8 /bin/bash -c 'printf "%s %s\n" "$KEPT" "${PERL_BADLANG-unset}"'""",
    stdout=b"yes unset\n",
)
# The timer must not depend on the caller's settings: -T makes kill refuse the PID, a missing module aborts.
for setting in ("PERL5OPT=-T", "PERL5OPT=-MCCHNoSuchModule", "PERL_SIGNALS=unsafe", "LC_ALL=no_SUCH.locale"):
    run_case(
        f"timeout with {setting}",
        f"export {setting} 2>/dev/null; timeout_run 1 /bin/sleep 30 2>/dev/null",
        stdout=b"",
        status=124,
        limit=6,
    )
run_case(
    "timeout with SIGALRM blocked by the caller",
    "timeout_run 1 /bin/sleep 30",
    stdout=b"",
    status=124,
    limit=6,
    preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGALRM]),
)

# The real delay before KILL leaves cch time to detach. Two seconds show the same thing here.
assert timeout_function.count("$left <= -15") == 1
quick = timeout_function.replace("$left <= -15", "$left <= -2")


# The commands below get three seconds to install their traps, which a loaded machine may need.
def run_quick(name, commands, *, stdout, status, limit):
    output, errors, returncode, elapsed = run_fixture(name, commands, limit=limit, deadline=limit + 8, function=quick)
    if output != stdout or returncode != status:
        raise SystemExit(f"FAIL: {name} returned {returncode}, stdout={output!r}, stderr={errors!r}")
    print(f"PASS: {name} ({elapsed:.3f}s, status {returncode}, no residual processes)")


run_quick(
    "a command that ignores TERM is killed",
    r"""timeout_run 3 /bin/bash -c 'trap "" TERM; printf "started\n"; while :; do /bin/sleep 1; done'""",
    stdout=b"started\n",
    status=124,
    limit=12,
)
run_quick(
    "a command that cleans up and succeeds after TERM still timed out",
    r"""timeout_run 3 /bin/bash -c 'trap "printf cleaned; exit 0" TERM; while :; do /bin/sleep 0.1; done'""",
    stdout=b"cleaned",
    status=124,
    limit=12,
)
# Neither descendant reacts to TERM, and both keep the pipe of the command substitution open.
stubborn = r"""/bin/bash -c "trap \"\" TERM; printf held; : >\"\$READY\"; exec /bin/sleep 60" &"""
run_quick(
    "a descendant holding the output is killed after a timeout",
    f"""export READY=/dev/null; out=$(timeout_run 3 /bin/bash -c '{stubborn} wait'); rc=$?; printf '%s' "$out"; exit "$rc" """,
    stdout=b"held",
    status=124,
    limit=12,
)
with tempfile.TemporaryDirectory(prefix="cch-timeout-test-") as directory:
    run_quick(
        "a descendant holding the output ends with its command",
        f"""export READY='{directory}/ready'
out=$(timeout_run 30 /bin/bash -c '{stubborn} until [ -e "$READY" ]; do /bin/sleep 0.1; done; exit 7'); rc=$?
printf '%s' "$out"; exit "$rc" """,
        stdout=b"held",
        status=7,
        limit=12,
    )
# Ending one command must not touch the caller's other processes, in its own group or in another one.
run_quick(
    "other processes of the caller survive a timeout",
    r"""
/bin/sleep 60 & same=$!
set -m; /bin/sleep 60 & other=$!; set +m
timeout_run 30 /bin/sleep 9 & running=$!
timeout_run 3 /bin/bash -c 'trap "" TERM; while :; do /bin/sleep 1; done'; rc=$?
kill -0 "$same" && kill -0 "$other" && kill -0 "$running" && wait "$running" && printf 'alive\n'
kill "$same" "$other"
exit "$rc"
""",
    stdout=b"alive\n",
    status=124,
    limit=20,
)


def start_fixture(commands, *, function=timeout_function):
    child = subprocess.Popen(["/bin/bash", "-c", "set -uo pipefail\n" + function + "\n" + commands],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             start_new_session=True)
    deadline = time.monotonic() + 10
    try:
        while time.monotonic() < deadline:
            members = session_members(child.pid)
            if any(name == "sleep" for *_, name in members):
                return child, members
            time.sleep(0.05)
    except SystemExit:
        # Without ps only the first group is known. The command's own group ends with its supervisor.
        kill_fixture_group(child.pid, grace=0)
        child.wait()
        raise
    kill_fixture_session(child.pid, grace=0)
    raise SystemExit("FAIL: the command did not start")


# Nothing may survive the caller, however it ends.
for name, stop, signum in (("KILL to its group", os.killpg, signal.SIGKILL), ("KILL to the shell", os.kill, signal.SIGKILL),
                           ("TERM to its group", os.killpg, signal.SIGTERM)):
    child, members = start_fixture("timeout_run 60 /bin/sleep 60; :")
    # A separate timer process could be orphaned whenever cleanup runs before its fork, which a loaded machine
    # does often enough to fail a release. Only the supervisor and the leader of the command's group may exist.
    names = sorted("perl" if member[3].startswith("perl") else member[3] for member in members)
    groups = {member[3]: member[2] for member in members}
    stop(child.pid, signum)
    child.wait()
    if kill_fixture_session(child.pid, grace=5):
        raise SystemExit(f"FAIL: processes survived their caller ({name})")
    if names != ["bash", "perl", "perl", "sleep"] or groups["bash"] != child.pid or groups["sleep"] == child.pid:
        raise SystemExit(f"FAIL: unexpected processes or groups around the command: {members}")
    print(f"PASS: nothing survives the caller ({name}), no separate timer process")
# The gate also calls timeout_run in subshells, which survive it, and may end before the timer has even started.
for name, function, commands in (
    ("a caller inside a subshell", timeout_function, "(timeout_run 60 /bin/sleep 60; :); :"),
    ("a timer that starts too late", timeout_function.replace("    exec /usr/bin/perl", "    /bin/sleep 1; exec /usr/bin/perl"),
     "timeout_run 60 /bin/sleep 60; :"),
):
    child, members = start_fixture(commands, function=function)
    os.kill(child.pid, signal.SIGKILL)
    # Whoever started the gate may read its output to the end before reaping it. Linux, where the gate
    # never runs, cannot tell such a process from a live one.
    if sys.platform != "darwin":
        child.wait()
    leaked = kill_fixture_session(child.pid, grace=8)
    child.wait()
    if leaked:
        raise SystemExit(f"FAIL: processes survived the gate ({name}): {members}")
    print(f"PASS: nothing survives the gate ({name})")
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

# These fork-heavy batches slow down several times over beside the parallel release tests. Both limits
# leave room for that but stay well below the timer, so a pipeline held until the timer still fails.
PIPELINE_TIMER = 30
BATCH_LIMIT = 20
SINGLE_LIMIT = 10
assert SINGLE_LIMIT < BATCH_LIMIT < PIPELINE_TIMER - REAP_GRACE_SECONDS
pipeline = r'''
export LC_ALL=C
TIMEFORMAT='%R'
for ((i = 0; i < 25; i++)); do
  { time n=$(timeout_run @TIMER@ printf 'a\nb\n' | wc -l | tr -d ' ') 2>&3; } 3>&2 2>&1 || exit "$?"
  if [ "$n" != 2 ]; then
    printf 'iteration %s returned %s instead of 2\n' "$((i + 1))" "$n" >&2
    exit 1
  fi
done
'''.replace("@TIMER@", str(PIPELINE_TIMER))
max_elapsed = 0.0
for batch in range(1, 21):
    name = f"pipeline command substitution batch {batch}"
    # Check each process group before even its earliest timer could expire.
    output, errors, returncode, _ = run_fixture(name, pipeline, limit=BATCH_LIMIT, deadline=BATCH_LIMIT)
    if returncode or errors:
        raise SystemExit(f"FAIL: {name} returned {returncode}, stderr={errors!r}")
    timings = [float(line) for line in output.splitlines()]
    if len(timings) != 25 or max(timings) >= SINGLE_LIMIT:
        raise SystemExit(f"FAIL: {name} expected 25 timings under {SINGLE_LIMIT}s, got {timings}")
    max_elapsed = max(max_elapsed, max(timings))
print(f"PASS: 500 pipeline command substitutions (max {max_elapsed:.3f}s, no residual processes)")

# Without the fix the orphaned timer holds the pipe open, or survives unnoticed if its output is detached.
unfixed = r'''
timeout_run() {
  local secs="$1"; shift
  "$@" 0<&0 & local p=$!
  ( sleep "$secs"; kill "$p" 2>/dev/null ) @REDIRECT@ & local w=$!
  wait "$p"; local rc=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  return "$rc"
}
'''
# On an idle machine an instant command can finish before the watchdog starts its timer, leaving no orphan.
held = pipeline.replace(r"printf 'a\nb\n'", r"""/bin/bash -c '/bin/sleep 0.2; printf "a\nb\n"'""")
assert held != pipeline
diagnostics = io.StringIO()
try:
    with contextlib.redirect_stderr(diagnostics):
        run_fixture("pipeline held by an unfixed watchdog", held, limit=SINGLE_LIMIT, deadline=SINGLE_LIMIT,
                    function=unfixed.replace("@REDIRECT@", ""))
except SystemExit as error:
    assert "did not complete within" in str(error), error
else:
    raise SystemExit("FAIL: the limits no longer catch a pipeline held until the timer")
snapshot = diagnostics.getvalue().splitlines()
assert snapshot and "PID PPID PGID STAT ELAPSED" in snapshot[0], snapshot
assert len(snapshot) > 1, "no live fixture processes captured"
if snapshot[1:] == [SNAPSHOT_UNAVAILABLE]:
    # This timeout is intentional. A stalled ps must not turn it into a gate failure.
    print(f"WARN: {SNAPSHOT_UNAVAILABLE} for intentional timeout", file=sys.stderr)
else:
    for line in snapshot[1:]:
        pid, ppid, pgid, state, elapsed = line.split()
        assert pid.isdigit() and ppid.isdigit() and pgid == snapshot[0].split()[1], line
print(f"PASS: a pipeline held by the unfixed watchdog exceeds {SINGLE_LIMIT}s")
run_fixture(
    "leak detector catches a timer orphaned by an unfixed watchdog",
    f"timeout_run {PIPELINE_TIMER} /bin/sleep 0.2",
    limit=2,
    deadline=5,
    expect_leak=True,
    function=unfixed.replace("@REDIRECT@", "</dev/null >/dev/null 2>&1"),
)
print("PASS: a timer orphaned by the unfixed watchdog is reported")

# Sanity-check that the reap grace window still catches genuinely leaked children.
run_fixture(
    "leak detector catches orphaned background process",
    r"""/bin/sleep 30 </dev/null >/dev/null 2>&1 &""",
    limit=2,
    deadline=5,
    expect_leak=True,
)
print("PASS: leak detector catches orphaned background process (caught and cleaned up)")
PY
