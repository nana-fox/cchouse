#!/usr/bin/env bash
# scripts/tests/test-m1-gate-workdir.sh — P0: m1-gate.sh must never delete anything but its own
# /tmp/cch-m1-gate.XXXXXX. A failing / lying mktemp must abort with exit 1 before the EXIT trap exists.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)" || exit 1
planted="" live_pid="" live="" stale="" mounted="" noise=""
cleanup() {
  if [ -n "$live_pid" ]; then kill "$live_pid" 2>/dev/null; wait "$live_pid" 2>/dev/null; fi
  if [ -n "$live" ]; then rmdir "$live/keep" "$live" 2>/dev/null; fi
  if [ -n "$mounted" ]; then hdiutil detach "$mounted" -quiet; fi
  if [ -n "$stale" ]; then rmdir "$stale/volume" "$stale" 2>/dev/null; fi
  if [ -n "$planted" ]; then rm -f -- "$planted"; fi
  if [ -n "$noise" ]; then rmdir "$noise" 2>/dev/null; fi
  rm -rf -- "$T"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
pass=0; failn=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; failn=$((failn + 1)); }

# A throw-away copy of the repo layout the gate needs, with sentinels that must survive.
REPO="$T/repo"; mkdir -p "$REPO/scripts" "$REPO/app/Sources/CCHCore"
cp "$HERE"/scripts/m1-gate{.sh,-kit.py,-manifest.swift} "$REPO/scripts/"
cp "$HERE/app/Sources/CCHCore/BaseManifest.swift" "$REPO/app/Sources/CCHCore/"
echo keep >"$REPO/SENTINEL"; mkdir -p "$T/victim"; echo keep >"$T/victim/SENTINEL"
ln -s "$T/victim" "$T/victim-link"

# shim NAME 'body' → PATH dir whose mktemp runs body
shim() { mkdir -p "$T/shim-$1"; printf '#!/bin/bash\n%s\n' "$2" >"$T/shim-$1/mktemp"; chmod +x "$T/shim-$1/mktemp"; echo "$T/shim-$1"; }
# record_shim → PATH dir whose mktemp is the real one, logging each created path to $T/work-paths.
record_shim() {
  mkdir -p "$T/shim-record"; : >"$T/work-paths"
  printf '#!/bin/bash\np="$(/usr/bin/mktemp "$@")" || exit\nprintf "%%s\\n" "$p" >>%q\nprintf "%%s\\n" "$p"\n' \
    "$T/work-paths" >"$T/shim-record/mktemp"
  chmod +x "$T/shim-record/mktemp"; echo "$T/shim-record"
}
# own_work_removed: exactly one gate work dir was created by this run, and it no longer exists.
own_work_removed() {
  local w; w="$(grep -E '^(/private)?/tmp/cch-m1-gate\.[A-Za-z0-9]{6}$' "$T/work-paths")" || return 1
  [ "$(printf '%s\n' "$w" | wc -l | tr -d ' ')" = 1 ] && [ ! -e "$w" ] && [ ! -L "$w" ]
}
run_gate() { # run_gate PATHDIR → exit code; cwd is the repo copy (cd "" would land here)
  (cd "$REPO" && PATH="$1:$PATH" CCH_GATE_REPORT_DIR="$T/reports" /bin/bash "$REPO/scripts/m1-gate.sh" Lx >"$T/out" 2>&1); echo $?
}
intact() { [ -f "$REPO/SENTINEL" ] && [ -f "$REPO/scripts/m1-gate.sh" ] && [ -f "$T/victim/SENTINEL" ]; }

for c in "fails:exit 1" "empty:exit 0" "blank:echo" "repo:echo $REPO" "dot:echo ." "root:echo /" \
         "victim:echo $T/victim" "symlink:echo $T/victim-link" "lookalike:echo /tmp/cch-m1-gate.../.." \
         "missing:echo /tmp/cch-m1-gate.ZZZZZZ"; do
  name="${c%%:*}"; body="${c#*:}"
  rc="$(run_gate "$(shim "$name" "$body")")"
  if [ "$rc" = 1 ] && intact && grep -q "nothing was deleted" "$T/out"; then ok; else bad "mktemp $name: rc=$rc"; fi
done

# A symlink planted at a pattern-matching path must not be followed or deleted.
L="/tmp/cch-m1-gate.$(python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(6)))')"
ln -s "$T/victim" "$L" || exit 1
planted="$L"
rc="$(run_gate "$(shim planted "echo $L")")"
if [ "$rc" = 1 ] && intact && [ -L "$L" ]; then ok; else bad "planted symlink: rc=$rc"; fi
rm -f -- "$planted" || exit 1

# A dangling symlink at the recorded workspace path is still a leftover.
ln -s "$T/missing-work-target" "$planted" || exit 1
[ -L "$planted" ] && [ ! -e "$planted" ] || exit 1
printf '%s\n' "$planted" >"$T/work-paths" || exit 1
! own_work_removed && ok || bad "recorded work path still has a dangling symlink"
rm -f -- "$planted" || exit 1
planted=""

# Real mktemp: the gate runs (unknown level → exit 2) and removes exactly its own directory.
# An unrelated leftover from another run (here an orphan the gate may reap) must not decide the result.
noise="$(mktemp -d /tmp/cch-m1-gate.XXXXXX)"
rc="$(run_gate "$(record_shim)")"
if [ "$rc" = 2 ] && intact && own_work_removed; then ok; else bad "real mktemp: rc=$rc, own work dir left behind"; fi

# A later run cleans orphaned work but preserves a workspace used by a running process.
stale="$(mktemp -d /tmp/cch-m1-gate.XXXXXX)"
live="$(mktemp -d /tmp/cch-m1-gate.XXXXXX)"
mkdir "$live/keep" "$stale/volume" "$T/payload"
printf 'scratch image
' >"$T/payload/keep"
hdiutil create -quiet -volname 'M1 stale fixture' -srcfolder "$T/payload" -format UDZO "$T/stale.dmg" || exit 1
mounted="$(cd "$stale/volume" && pwd -P)"
hdiutil attach "$T/stale.dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet || exit 1
# Start with a known orphan: the gate only detaches images whose volumes it
# can account for. Wait for the fixture, never retry the cleanup under test.
python3 -I - "$T/stale.dmg" "$mounted" <<'PY' || exit 1
import os, plistlib, subprocess, sys, time

image, target = map(os.path.realpath, sys.argv[1:])
deadline = time.monotonic() + 15
while True:
    info = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=15))
    for disk in info["images"]:
        if os.path.realpath(disk.get("image-path", "")) != image:
            continue
        volumes = {os.path.realpath(v["mount-point"]) for v in disk["system-entities"] if "mount-point" in v}
        if volumes == {target} and os.path.ismount(target):
            sys.exit(0)
    if time.monotonic() >= deadline:
        sys.exit("FAIL: stale fixture mount was not visible to hdiutil and the filesystem")
    time.sleep(0.2)
PY
(cd "$live" && exec sleep 30) &
live_pid=$!
while ! lsof -a -p "$live_pid" -d cwd -Fn 2>/dev/null | grep -Fq "$(cd "$live" && pwd -P)"; do
  kill -0 "$live_pid" 2>/dev/null || exit 1
done
rc="$(run_gate /usr/bin)"
if [ "$rc" = 2 ] && [ ! -e "$stale" ] && [ -d "$live/keep" ] &&
   ! mount | grep -Fq " on $mounted ("; then
  stale="" mounted=""
  ok
else
  bad "detach and reap only workspace without live process (rc=$rc)"
  cat "$T/out" >&2
fi
kill "$live_pid"
wait "$live_pid" 2>/dev/null || true
live_pid=""
rmdir "$live/keep" "$live"
live=""

# A failed clone and a HUP after a clone must both remove every file staged inside WORK.
BASE="$T/input-base"
mkdir -p "$BASE" "$REPO/app/build/cchouse.app/Contents/"{MacOS,Resources/bin} "$T/clone-shim"
printf 'original\n' >"$BASE/debian13-arm64.raw"
printf 'original EFI\n' >"$BASE/debian13-arm64.efi"
disk_sha="$(shasum -a 256 <"$BASE/debian13-arm64.raw" | cut -d' ' -f1)"
efi_sha="$(shasum -a 256 <"$BASE/debian13-arm64.efi" | cut -d' ' -f1)"
cat >"$BASE/manifest.json" <<JSON
{
  "version": "fixture",
  "disk_id": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "built_at": "2026-12-04T00:00:00Z",
  "disk": {"sha256":"$disk_sha","size_bytes":9},
  "efi": {"sha256":"$efi_sha"}
}
JSON
for binary in MacOS/cchouse Resources/bin/cch; do
  printf '#!/bin/sh\nexit 99\n' >"$REPO/app/build/cchouse.app/Contents/$binary"
  chmod +x "$REPO/app/build/cchouse.app/Contents/$binary"
done
cat >"$T/clone-shim/cp" <<'SH'
#!/bin/bash
/bin/cp "$@" || exit
destination="${@: -1}"
case "$destination" in
  */accounts/gate01/disk.raw)
    printf '%s\n' "$destination" >"$CLONE_LOG"
    touch "$TMPDIR/child-temp"
    [ "$CLONE_MODE" != hup ] || kill -HUP "$PPID"
    exit 1 ;;
esac
SH
chmod +x "$T/clone-shim/cp"
for mode in fail hup; do
  log="$T/$mode.clone"
  PATH="$T/clone-shim:$PATH" CCH_GATE_BASE="$BASE" CCH_GATE_NODES="" CCH_GATE_REPORT_DIR="$T" \
    CLONE_LOG="$log" CLONE_MODE="$mode" /bin/bash "$REPO/scripts/m1-gate.sh" L2 >"$T/$mode.out" 2>&1
  rc=$?
  expected=1; [ "$mode" != hup ] || expected=129
  if [ -s "$log" ]; then
    work="$(cat "$log")"; work="${work%/home/accounts/gate01/disk.raw}"
    if [ "$rc" = "$expected" ] && [ ! -e "$work" ] && [ -f "$BASE/debian13-arm64.raw" ] && intact; then
      ok; continue
    fi
  fi
  bad "$mode: rc=$rc, clone was not reached or work dir was left behind"
done

# Static guards: no bare rm -rf of WORK, trap registered only after validation.
G="$HERE/scripts/m1-gate.sh"
[ "$(grep -c 'rm -rf' "$G")" = 1 ] && grep -q 'if valid_work "$WORK" && rm -rf -- "$WORK"' "$G" && ok || bad "single guarded rm -rf"
v="$(grep -n 'invalid private work directory' "$G" | head -1 | cut -d: -f1)"; t="$(grep -n '^trap cleanup EXIT' "$G" | cut -d: -f1)"
[ -n "$v" ] && [ -n "$t" ] && [ "$v" -lt "$t" ] && ok || bad "trap registered after validation"

echo "m1-gate-workdir: $pass passed, $failn failed"
[ "$failn" = 0 ]
