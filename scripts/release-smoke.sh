#!/usr/bin/env bash
# Launch the packaged App against fresh, private roots and attest the actual observations.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-smoke: $*" >&2; exit 1; }
dmg="" receipt="" mounted=""
case "$#" in
  1) app="$1" ;;
  4) [ "$1" = --dmg ] && [ "$3" = --receipt ] ||
       die 'expected --dmg IMAGE --receipt FILE'
     dmg="$2"; receipt="$4" ;;
  *) die 'usage: release-smoke.sh MOUNTED_APP | --dmg IMAGE --receipt FILE' ;;
esac
work="$(mktemp -d /tmp/cch-release-smoke.XXXXXX)"
work="$(cd "$work" && pwd -P)"
cleanup() {
  local rc=$? mounts
  trap '' HUP INT TERM
  if [ -n "$mounted" ] && ! hdiutil detach "$mounted" -quiet; then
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
  digest="$(sha256 "$dmg")"
  mounted="$work/volume"
  mkdir "$mounted"
  hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet
  app="$mounted/cchouse.app"
fi
pin="$(python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$app")"
python3 -I - "$app" "$work" "$pin" "$ROOT/scripts/confirm-runtime.swift" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

app, work = map(Path, sys.argv[1:3])
pin = json.loads(sys.argv[3])
manifest = json.loads((app / "Contents/Resources/runtime-manifest.json").read_bytes())
binary = (app / "Contents/MacOS/cchouse").resolve()

def await_launch(home, name, check, timeout):
    log = work / (name + ".log")
    with log.open("wb") as stream:
        env = dict(os.environ, CCHOUSE_HOME=str(home))
        env.pop("CCH_LAUNCHED_BY_CLI", None)
        process = subprocess.Popen([binary], env=env, stdout=stream, stderr=stream, start_new_session=True)
        try:
            if name == "fresh":
                subprocess.run(["swift", sys.argv[4], str(process.pid)], check=True, timeout=90)
            deadline = time.monotonic() + timeout
            while not check(log):
                if name == "fresh":
                    for line in log.read_text(errors="replace").splitlines():
                        if "cchouse: runtime preparation failed:" in line:
                            sys.exit(line.partition("cchouse: ")[2])
                if process.poll() is not None or time.monotonic() >= deadline:
                    sys.exit(f"release-smoke: {name} did not reach its expected state")
                time.sleep(0.25)
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                status = process.wait(25)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                sys.exit(f"release-smoke: {name} did not drain before exit")
            if name == "fresh" and status != 0:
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
if [ -n "$dmg" ]; then
  hdiutil detach "$mounted" -quiet || die 'could not detach candidate'
  mounted=""
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'DMG changed during smoke'
  commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["guestd_commit"])' <<<"$pin")"
  python3 -I "$ROOT/scripts/release-acceptance.py" smoke-receipt "$receipt" "$commit" "$digest" "$pin"
fi
