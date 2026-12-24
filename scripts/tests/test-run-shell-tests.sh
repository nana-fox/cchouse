#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/scripts/run-shell-tests.py"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

if python3 -I "$RUNNER" >/dev/null 2>&1; then
  echo "FAIL: expected non-zero for empty argv" >&2
  exit 1
fi

if python3 -I "$RUNNER" "$work/does-not-exist.sh" >/dev/null 2>&1; then
  echo "FAIL: expected non-zero for missing script" >&2
  exit 1
fi

# Verify M1-gate scripts never run concurrently while unrelated scripts do run in parallel.
mkdir "$work/scripts"
cat >"$work/scripts/test-m1-gate-a.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.35
echo "m1-a-ok"
SH
cat >"$work/scripts/test-m1-gate-b.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.35
echo "m1-b-ok"
SH
cat >"$work/scripts/test-release-base-cache-fixture.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
# References cch-m1-gate cleanup scope by content
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.25
echo "m1-content-ok"
SH
cat >"$work/scripts/test-fast-one.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
touch "$work/p1"
for _ in \$(seq 1 50); do
  [ -e "$work/p2" ] && { echo "parallel-1-ok"; exit 0; }
  sleep 0.05
done
echo "FAIL: independent scripts did not run concurrently" >&2
exit 1
SH
cat >"$work/scripts/test-fast-two.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
touch "$work/p2"
for _ in \$(seq 1 50); do
  [ -e "$work/p1" ] && { echo "parallel-2-ok"; exit 0; }
  sleep 0.05
done
echo "FAIL: independent scripts did not run concurrently" >&2
exit 1
SH

out="$(CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh)"
grep -q "Summary: 5/5 passed" <<<"$out"
grep -q "m1-a-ok" <<<"$out"
grep -q "m1-b-ok" <<<"$out"
grep -q "m1-content-ok" <<<"$out"
grep -q "parallel-1-ok" <<<"$out"
grep -q "parallel-2-ok" <<<"$out"

# Verify exit-code propagation when either an M1-lane script or standalone script fails.
cat >"$work/scripts/test-m1-gate-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "m1-intentional-failure"
exit 7
SH
if CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh >"$work/fail.out" 2>&1; then
  echo "FAIL: expected runner failure when M1 script failed" >&2
  exit 1
fi
grep -q "Summary: 5/6 passed" "$work/fail.out"
grep -q "FAILED: $work/scripts/test-m1-gate-fail.sh (exit 7" "$work/fail.out"
rm -f "$work/scripts/test-m1-gate-fail.sh"

cat >"$work/scripts/test-standalone-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "standalone-intentional-failure"
exit 3
SH
if CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh >"$work/fail2.out" 2>&1; then
  echo "FAIL: expected runner failure when standalone script failed" >&2
  exit 1
fi
grep -q "Summary: 5/6 passed" "$work/fail2.out"
grep -q "FAILED: $work/scripts/test-standalone-fail.sh (exit 3" "$work/fail2.out"
rm -f "$work/scripts/test-standalone-fail.sh"

# Verify invalid --lane is rejected.
if python3 -I "$RUNNER" --lane invalid --list >/dev/null 2>&1; then
  echo "FAIL: expected non-zero for invalid --lane" >&2
  exit 1
fi

# Verify lane partitioning: disjoint, exhaustive over all repo shell tests,
# no stale LINUX_LANE_TESTS entries, and unlisted tests default to macos.
python3 -I - "$ROOT" "$RUNNER" "$work" <<'PY'
import importlib.util
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
runner = Path(sys.argv[2]).resolve()
work = Path(sys.argv[3]).resolve()

spec = importlib.util.spec_from_file_location("run_shell_tests", runner)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def list_lane(lane, cwd=root, extra=()):
    out = subprocess.check_output(
        ["python3", "-I", str(runner), "--lane", lane, "--list", *extra],
        cwd=cwd,
        text=True,
    )
    return [line for line in out.splitlines() if line]

disk_all = sorted(
    p.relative_to(root).as_posix()
    for rel_dir in ("scripts/tests", "guest-image/tests")
    for p in (root / rel_dir).glob("test-*.sh")
    if p.is_file()
)
all_lane = list_lane("all")
linux_lane = list_lane("linux")
macos_lane = list_lane("macos")

assert all_lane == disk_all, f"all lane mismatch: {set(all_lane) ^ set(disk_all)}"
linux_set = set(linux_lane)
macos_set = set(macos_lane)
all_set = set(disk_all)

assert len(linux_lane) == len(linux_set), "duplicate entries in linux lane"
assert len(macos_lane) == len(macos_set), "duplicate entries in macos lane"
assert linux_set.isdisjoint(macos_set), f"overlap between linux and macos: {linux_set & macos_set}"
assert (linux_set | macos_set) == all_set, f"union mismatch: {(linux_set | macos_set) ^ all_set}"
assert mod.LINUX_LANE_TESTS <= all_set, f"stale LINUX_LANE_TESTS entries: {mod.LINUX_LANE_TESTS - all_set}"
assert linux_set == mod.LINUX_LANE_TESTS

# Representative checks across A/B/C classes
for expected_linux in (
    "scripts/tests/test-ci-workflows.sh",
    "scripts/tests/test-m1-gate-secrets.sh",
    "scripts/tests/test-run-shell-tests.sh",
    "guest-image/tests/test-color-scheme.sh",
    "guest-image/tests/test-ime-bridge.sh",
):
    assert expected_linux in linux_set, f"{expected_linux} missing from linux lane"

for expected_macos in (
    "scripts/tests/test-release.sh",
    "scripts/tests/test-install-sh.sh",
    "scripts/tests/test-ci-native.sh",
    "scripts/tests/test-m1-gate-hostile.sh",
    "guest-image/tests/test-data-root-guard.sh",
    "guest-image/tests/test-first-use-claude.sh",
    "guest-image/tests/test-write-manifest.sh",
):
    assert expected_macos in macos_set, f"{expected_macos} missing from macos lane"
    assert expected_macos not in linux_set, f"{expected_macos} must not be in linux lane"

# Any unlisted/new test script defaults to the macos lane (never silently skipped).
unlisted = work / "scripts/test-new-unlisted.sh"
unlisted.write_text("#!/usr/bin/env bash\necho unlisted-ok\n")
assert list_lane("linux", extra=(str(unlisted),)) == []
assert list_lane("macos", extra=(str(unlisted),)) == [str(unlisted)]
assert list_lane("all", extra=(str(unlisted),)) == [str(unlisted)]

# Discovery also works when invoked from outside the repository root.
linux_from_outside = list_lane("linux", cwd=work)
assert sorted(Path(p).resolve().relative_to(root).as_posix() for p in linux_from_outside) == linux_lane

# Explicit filter leaving zero scripts exits 0 cleanly.
zero = subprocess.run(
    ["python3", "-I", str(runner), "--lane", "linux", str(unlisted)],
    capture_output=True,
    text=True,
)
assert zero.returncode == 0, zero.stderr
assert "Summary: 0/0 passed" in zero.stdout

# SIGTERM must terminate active test scripts and their descendant processes (no orphans).
import os, signal, time
hang_dir = work / "sigterm"
hang_dir.mkdir()
hang_script = hang_dir / "test-hang.sh"
hang_script.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
sleep 60 &
child_pid=$!
printf '%s\\n' "$$" > "{hang_dir}/bash.pid"
printf '%s\\n' "$child_pid" > "{hang_dir}/sleep.pid"
touch "{hang_dir}/ready"
wait "$child_pid"
""")
proc = subprocess.Popen(
    ["python3", "-I", str(runner), str(hang_script)],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline and not (hang_dir / "ready").exists():
    time.sleep(0.05)
assert (hang_dir / "ready").exists(), "hang script did not start in time"
bash_pid = int((hang_dir / "bash.pid").read_text().strip())
sleep_pid = int((hang_dir / "sleep.pid").read_text().strip())
proc.send_signal(signal.SIGTERM)
_, err = proc.communicate(timeout=10)
assert proc.returncode == 143, f"expected 143 on SIGTERM, got {proc.returncode}: {err!r}"
for label, pid in (("bash", bash_pid), ("sleep", sleep_pid)):
    dead = False
    for _ in range(40):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            dead = True
            break
        time.sleep(0.05)
    assert dead, f"orphan {label} process {pid} survived SIGTERM"

# --exclude drops discovered tests and refuses paths that would not have run.
excluded = list_lane("all", extra=("--exclude", "scripts/tests/test-release.sh",
                                   "--exclude", "scripts/tests/test-install-sh.sh"))
assert excluded == [p for p in disk_all if p not in ("scripts/tests/test-release.sh", "scripts/tests/test-install-sh.sh")]
typo = subprocess.run(["python3", "-I", str(runner), "--lane", "all", "--list", "--exclude", "scripts/tests/test-nope.sh"],
                      cwd=root, capture_output=True, text=True)
assert typo.returncode == 2 and "not selected" in typo.stderr, typo

# --fail-fast stops the remaining tests and their descendants on the first failure.
fast_dir = work / "fail-fast"
fast_dir.mkdir()
(fast_dir / "test-fails.sh").write_text("#!/usr/bin/env bash\nsleep 0.3\nexit 4\n")
(fast_dir / "test-slow.sh").write_text(f"""#!/usr/bin/env bash
sleep 60 &
printf '%s\\n' "$!" > "{fast_dir}/sleep.pid"
wait
""")
started = time.monotonic()
fast = subprocess.run(["python3", "-I", str(runner), "--fail-fast", *map(str, sorted(fast_dir.glob("test-*.sh")))],
                      capture_output=True, text=True, timeout=20, env=dict(os.environ, CCH_SHELL_TEST_JOBS="2"))
assert fast.returncode == 1 and time.monotonic() - started < 8, fast
assert "FAILED: " + str(fast_dir / "test-fails.sh") + " (exit 4" in fast.stderr, fast
sleep_pid = int((fast_dir / "sleep.pid").read_text())
for _ in range(40):
    try:
        os.kill(sleep_pid, 0)
    except ProcessLookupError:
        break
    time.sleep(0.05)
else:
    raise AssertionError(f"--fail-fast left sleep {sleep_pid} running")

# A child that ignores TERM outlives its test shell. Cancelling must still kill the whole group,
# whether the child closed the output pipe or keeps it open and would block the reader.
for output in ("closed", "inherited"):
    for trigger in ("fail-fast", "TERM", "INT"):
        case_dir = work / f"stubborn-{output}-{trigger}"
        case_dir.mkdir()
        redirect = ">/dev/null 2>&1" if output == "closed" else ""
        (case_dir / "test-stubborn.sh").write_text(f"""#!/usr/bin/env bash
(trap '' TERM; exec sleep 25) {redirect} &
printf '%s\\n' "$!" >"{case_dir}/pid.tmp"
sleep 0.2
mv "{case_dir}/pid.tmp" "{case_dir}/pid"
wait
""")
        (case_dir / "test-trigger.sh").write_text(f"""#!/usr/bin/env bash
until [ -e "{case_dir}/pid" ]; do sleep 0.05; done
{'exit 7' if trigger == 'fail-fast' else 'exit 0'}
""")
        proc = subprocess.Popen(["python3", "-I", str(runner), "--fail-fast", *map(str, sorted(case_dir.glob("test-*.sh")))],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=dict(os.environ, CCH_SHELL_TEST_JOBS="2"))
        while not (case_dir / "pid").exists():
            assert proc.poll() is None, proc.communicate()
            time.sleep(0.05)
        started = time.monotonic()
        if trigger != "fail-fast":
            proc.send_signal(getattr(signal, f"SIG{trigger}"))
        stubborn = int((case_dir / "pid").read_text())
        try:
            proc.communicate(timeout=15)
            for _ in range(40):
                try:
                    os.kill(stubborn, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            else:
                raise AssertionError(f"{trigger} left a TERM-ignoring child running (output {output})")
        finally:
            for pid, stop in ((stubborn, os.kill), (proc.pid, os.kill)):
                try:
                    stop(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            proc.wait()
        assert proc.returncode == {"fail-fast": 1, "TERM": 143, "INT": 130}[trigger], (output, trigger, proc.returncode)

# A signal that lands while the runner is inside threading's own locking must still cancel at once.
# The wrapper sends it at that exact point, once the long test is running and the runner's main thread wakes up.
race_dir = work / "signal-in-lock"
race_dir.mkdir()
(race_dir / "test-long.sh").write_text(f"#!/usr/bin/env bash\ntouch '{race_dir}/ready'\nexec sleep 25\n")
(race_dir / "test-short.sh").write_text(f"#!/usr/bin/env bash\nuntil [ -e '{race_dir}/ready' ]; do sleep 0.05; done\n")
wrapper = f"""
import os, runpy, signal, sys, threading
original, sent = threading.Condition._acquire_restore, []
def acquire_restore(self, state):
    if not sent and threading.current_thread() is threading.main_thread() and os.path.exists({str(race_dir / "ready")!r}):
        sent.append(1)
        os.kill(os.getpid(), signal.SIGINT)
    original(self, state)
threading.Condition._acquire_restore = acquire_restore
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
race = subprocess.run(["python3", "-I", "-c", wrapper, str(runner), *map(str, sorted(race_dir.glob("test-*.sh")))],
                      capture_output=True, text=True, timeout=40, env=dict(os.environ, CCH_SHELL_TEST_JOBS="2"))
assert race.returncode == 130 and "Interrupted by signal 2" in race.stderr, race

# A script that exits while its own background child still runs takes the same path: the child is stopped,
# the runner does not wait for the child to close the output, and no output is lost.
for output in ("closed", "inherited"):
    case_dir = work / f"own-child-{output}"
    case_dir.mkdir()
    redirect = ">/dev/null 2>&1" if output == "closed" else ""
    (case_dir / "test-own-child.sh").write_text(f"""#!/usr/bin/env bash
(trap '' TERM; exec sleep 25) {redirect} &
printf '%s\\n' "$!" >"{case_dir}/pid"
sleep 0.2
echo own-child-failed
exit 7
""")
    started = time.monotonic()
    proc = subprocess.Popen(["python3", "-I", str(runner), "--fail-fast", str(case_dir / "test-own-child.sh")],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        out, err = proc.communicate(timeout=15)
        assert proc.returncode == 1 and "(exit 7," in err and "\nown-child-failed\n" in out, (output, out, err)
        stubborn = int((case_dir / "pid").read_text())
        for _ in range(40):
            try:
                os.kill(stubborn, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise AssertionError(f"a failed script left its own child running (output {output})")
    finally:
        for pid in (int((case_dir / "pid").read_text()), proc.pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        proc.wait()

# A passing script's output is replayed whole and in order, stdout and stderr interleaved as written.
ordered = work / "test-ordered.sh"
ordered.write_text("#!/usr/bin/env bash\nfor i in $(seq 1 3000); do echo \"out $i\"; echo \"err $i\" >&2; done\nprintf 'no newline'\n")
passed = subprocess.run(["python3", "-I", str(runner), str(ordered)], capture_output=True, text=True)
expected = "".join(f"out {i}\nerr {i}\n" for i in range(1, 3001)) + "no newline\nSummary: 1/1 passed"
assert passed.returncode == 0 and f"s) ===\n{expected}" in passed.stdout, passed.stdout[-300:]
PY

echo "PASS: run-shell-tests parallel execution, M1 serialization, lane partition, and exit propagation"
