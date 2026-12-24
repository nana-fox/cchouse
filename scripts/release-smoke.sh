#!/usr/bin/env bash
# Launch the packaged App against fresh, private roots and attest the actual observations.
# layout-only: the signed binary starts and refuses a layout 2 root without touching it.
# full: also provisions an empty root from scratch (no download cache) and checks every pin.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-smoke: $*" >&2; exit 1; }
usage='usage: release-smoke.sh [--mode layout-only|full] MOUNTED_APP | [--mode layout-only|full] --dmg IMAGE --receipt FILE'
mode=full dmg="" receipt="" mounted="" py_pid=""
if [ "${1:-}" = --mode ]; then
  [ "$#" -ge 2 ] && { [ "$2" = layout-only ] || [ "$2" = full ]; } || die "$usage"
  mode="$2"; shift 2
fi
case "$#" in
  1) app="$1" ;;
  4) [ "$1" = --dmg ] && [ "$3" = --receipt ] ||
       die 'expected --dmg IMAGE --receipt FILE'
     dmg="$2"; receipt="$4" ;;
  *) die "$usage" ;;
esac
work="$(mktemp -d /tmp/cch-release-smoke.XXXXXX)"
work="$(cd "$work" && pwd -P)"
# hdiutil exits 16 (EBUSY) while something still holds the volume. Any other failure is final.
detach_image() {
  local attempt rc
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    rc=0
    hdiutil detach "$1" -quiet || rc=$?
    if [ "$rc" -ne 16 ] || [ "$attempt" -eq 10 ]; then return "$rc"; fi
    echo "release-smoke: volume is busy, retrying the detach in ${attempt}s (attempt $((attempt + 1))/10)" >&2
    sleep "$attempt"
  done
}
cleanup() {
  local rc=$? mounts deadline
  trap '' HUP INT TERM
  if [ -n "$py_pid" ] && kill -0 "$py_pid" 2>/dev/null; then
    kill -TERM "$py_pid" 2>/dev/null || true
    deadline=$((SECONDS + 8))
    while kill -0 "$py_pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.2
    done
    if kill -0 "$py_pid" 2>/dev/null; then
      kill -KILL "$py_pid" 2>/dev/null || true
    fi
    wait "$py_pid" 2>/dev/null || true
    py_pid=""
  fi
  if [ -n "$mounted" ] && ! detach_image "$mounted"; then
    mounts="$(mount)" || die 'could not inspect mounts; retained scratch'
    [[ "$mounts" != *" on $mounted ("* ]] || die 'could not detach DMG; retained scratch'
  fi
  rm -rf -- "$work" || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

sha256() { shasum -a 256 <"$1" | awk '{print $1}'; }
if [ -n "$dmg" ]; then
  # release.sh re-checks this digest after the smoke, before acceptance.
  digest="$(sha256 "$dmg")"
  mounted="$work/volume"
  mkdir "$mounted"
  hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet
  app="$mounted/cchouse.app"
fi
pin="$(python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$app")"
python3 -I - "$app" "$work" "$pin" "$mode" <<'PY' &
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

app, work = map(Path, sys.argv[1:3])
pin = json.loads(sys.argv[3])
mode = sys.argv[4]
manifest = json.loads((app / "Contents/Resources/runtime-manifest.json").read_bytes())
binary = (app / "Contents/MacOS/cchouse").resolve()

cancelled = False
cancel_code = 0
cancel_at = None
in_drain = False
active_process = None


def handle_signal(signum, _frame):
    global cancelled, cancel_code, cancel_at
    if not cancelled:
        cancelled = True
        cancel_code = 128 + signum
        cancel_at = time.monotonic()
    if in_drain:
        proc = active_process
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        return
    sys.exit(cancel_code)


signal.signal(signal.SIGTERM, handle_signal)
signal.signal(signal.SIGINT, handle_signal)


def pgroup_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    try:
        res = subprocess.run(["ps", "-o", "state=", "-g", str(pgid)], capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.SubprocessError):
        return True
    if res.returncode != 0:
        return True
    states = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    if not states:
        return True
    return any(not s.startswith("Z") for s in states)

def runtime_failure(log):
    prefix = "cchouse: "
    marker = prefix + "runtime preparation failed:"
    if marker not in log.read_text(errors="replace"):
        return None

    # Give the App time to finish writing the diagnostic before draining it.
    time.sleep(0.5)
    lines = iter(log.read_text(errors="replace").splitlines())
    for line in lines:
        if marker in line:
            block = [line[line.index(marker) + len(prefix):]]
            for continuation in lines:
                if re.match(r"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}", continuation):
                    break
                block.append(continuation)
            return "\n".join(block)
    return None


def transient_download(failure):
    """True only for the App's own reports of a transport error or a busy server, from every source it tried."""
    # Keep the codes in step with TransientNetworkRetry in the App.
    codes = r"-(?:1001|1003|1004|1005|1006|1009|1200|2000)"
    prefix = "runtime preparation failed: "
    if re.fullmatch(re.escape(prefix) + r"准备未完成，请重试。 NSURLErrorDomain \(" + codes + r"\)\s*", failure):
        return True
    sources = failure.removeprefix(prefix + "下载未完成，请稍后重试。 ")
    return sources != failure and all(
        re.fullmatch(r"[^（）]+（(?:下载中断（" + codes + r"）|HTTP (?:408|429|5\d\d))）\s*", line)
        for line in sources.splitlines() or [""])


def await_launch(home, name, check, timeout):
    global active_process, in_drain
    log = work / (name + ".log")
    with log.open("wb") as stream:
        env = dict(os.environ, CCHOUSE_HOME=str(home), CCH_BACKGROUND="1")
        env.pop("CCH_LAUNCHED_BY_CLI", None)
        process = subprocess.Popen([binary], env=env, stdout=stream, stderr=stream, start_new_session=True)
        active_process = process
        failure = None
        try:
            deadline = time.monotonic() + timeout
            while not check(log):
                if name == "fresh":
                    failure = runtime_failure(log)
                    if failure is not None:
                        print(failure, file=sys.stderr, flush=True)
                        # release.sh may start over from an empty root on 75 (EX_TEMPFAIL).
                        sys.exit(75 if transient_download(failure) else 1)
                if process.poll() is not None or time.monotonic() >= deadline:
                    sys.exit(f"release-smoke: {name} did not reach its expected state")
                time.sleep(0.25)
        finally:
            in_drain = True
            try:
                # Reap an exited App before signalling its group. On macOS an
                # unreaped leader can make killpg fail with EPERM.
                process.poll()
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    if process.poll() is None or pgroup_alive(process.pid):
                        raise
                drain_deadline = time.monotonic() + 25.0
                while process.poll() is None or pgroup_alive(process.pid):
                    effective = drain_deadline
                    if cancelled:
                        effective = min(drain_deadline, (cancel_at or time.monotonic()) + 5.0)
                    if time.monotonic() >= effective:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        if process.poll() is None:
                            process.wait()
                        kill_deadline = time.monotonic() + 2.0
                        while pgroup_alive(process.pid) and time.monotonic() < kill_deadline:
                            time.sleep(0.05)
                        if not cancelled:
                            sys.exit(f"release-smoke: {name} did not drain before exit")
                        break
                    time.sleep(0.1)
                status = process.returncode if process.poll() is not None else process.wait()
                if not cancelled and pgroup_alive(process.pid):
                    sys.exit(f"release-smoke: {name} child processes survived drain")
            finally:
                active_process = None
                in_drain = False
            if cancelled:
                sys.exit(cancel_code)
            if name == "fresh" and failure is None and status != 0:
                sys.exit(f"release-smoke: fresh App exited with status {status}")

def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()

old = work / "old"
old.mkdir()
marker, sentinel = old / "layout-version", old / "sentinel"
marker.write_bytes(b"2\n")
sentinel.write_bytes(b"preserve me\n")
before = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes()) for p in old.iterdir()}
await_launch(old, "old", lambda log: "refusing data root" in log.read_text(errors="replace"), 30)
after = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes()) for p in old.iterdir()}
if after != before:
    sys.exit("release-smoke: layout 2 data changed")
print("PASS layout-version=2 refused with original files intact", flush=True)

if mode == "layout-only":
    sys.exit(0)

home = work / "fresh"
home.mkdir()
await_launch(home, "fresh", lambda _: (home / "claude-bin/current").is_file() and (home / "base/manifest.json").is_file(), 1800)
base = home / "base"
local = json.loads((base / "manifest.json").read_bytes())
claude = manifest["claude_code"]
version = (home / "claude-bin/current").read_text().strip()
if (home / "layout-version").read_text().strip() != "3" or local["disk_id"] != pin["disk_id"] or local["version"] != pin["version"]:
    sys.exit("release-smoke: fresh layout or system disk identity disagrees with the signed manifest")
if (digest(base / "debian13-arm64.raw") != local["disk"]["sha256"]
        or digest(base / "debian13-arm64.efi") != local["efi"]["sha256"]
        or version != claude["version"]
        or digest(home / "claude-bin/versions" / version / "claude") != claude["raw_sha256"]):
    sys.exit("release-smoke: fresh system disk or Claude Code hash disagrees with its pin")
if list((home / "run").glob("base-staging-*")):
    sys.exit("release-smoke: provisioner staging survived shutdown")
print("PASS empty-root setup produced verified layout 3 media and pinned Claude Code")
PY
py_pid=$!
py_rc=0
wait "$py_pid" || py_rc=$?
py_pid=""
[ "$py_rc" -eq 0 ] || exit "$py_rc"
if [ -n "$dmg" ]; then
  detach_image "$mounted" || die 'could not detach candidate'
  mounted=""
  commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["guestd_commit"])' <<<"$pin")"
  python3 -I "$ROOT/scripts/release-acceptance.py" smoke-receipt "$receipt" "$commit" "$digest" "$pin" "$mode"
fi
