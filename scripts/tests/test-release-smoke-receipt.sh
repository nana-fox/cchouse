#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir -p evidence tools fixture.app/Contents/{MacOS,Resources/guest}
chmod 700 evidence
printf 'candidate image\n' >candidate.dmg
export FIXTURE="$work" PATH="$work/tools:$PATH"
python3 - <<'PY'
import hashlib, json, plistlib
from pathlib import Path
contents = Path("fixture.app/Contents")
res = contents / "Resources"
guest = b"a" * 40
(res / "guest/cch-guestd").write_bytes(guest)
(res / "Packages.gz").write_bytes(b"index")
(contents / "Info.plist").write_bytes(plistlib.dumps(dict(CCHGitCommit="a" * 40, CCHGuestdCommit="a" * 40,
    CCHGuestBinChecksums={"cch-guestd": hashlib.sha256(guest).hexdigest()})))
(res / "runtime-manifest.json").write_text(json.dumps(dict(disk_id="b" * 64, manifest_version="13.1.2",
    claude_code=dict(version="2.1.1", raw_sha256=hashlib.sha256(b"Claude").hexdigest(),
                     zst_sha256=hashlib.sha256(b"zst").hexdigest(), zst_size_bytes=3),
    debian_image=dict(sha256=hashlib.sha256(b"image").hexdigest(), size_bytes=5),
    deb_packages=[dict(sha256=hashlib.sha256(b"deb").hexdigest(), size_bytes=3)],
    packages_index=dict(resource="Packages.gz", sha256=hashlib.sha256(b"index").hexdigest()))))
PY
cat >tools/hdiutil <<'STUB'
#!/usr/bin/env bash
set -eu
case "$1" in
  attach)
    [[ "$*" == *" -readonly "* ]]
    # The candidate itself is mounted; no private copy is made.
    printf '%s\n' "$2" >>attached
    while [ "$1" != -mountpoint ]; do shift; done
    cp -R fixture.app "$2/cchouse.app" ;;
  detach)
    # hdiutil exits 16 while something still holds the volume.
    if [ -n "${DETACH_RC:-}" ] && { [ -n "${DETACH_FOREVER:-}" ] || [ ! -e "$FIXTURE/detach-tried" ]; }; then
      echo tried >>"$FIXTURE/detach-tried"
      exit "$DETACH_RC"
    fi
    [ -d "$2/cchouse.app" ] ;;
esac
STUB
cat >fixture.app/Contents/MacOS/cchouse <<'STUB'
#!/usr/bin/env python3
import hashlib, json, os, signal, subprocess, sys, time
from pathlib import Path
home = Path(os.environ["CCHOUSE_HOME"])
assert os.environ.get("CCH_BACKGROUND") == "1", f"expected CCH_BACKGROUND=1, got {os.environ.get('CCH_BACKGROUND')!r}"
fixture = Path(os.environ["FIXTURE"])
with (fixture / "events").open("a") as stream:
    print(home.name, file=stream)
def on_term(*_):
    if os.getenv("SLOW_DRAIN") and home.name == "fresh":
        (fixture / "draining").write_text("1")
        time.sleep(1.5)
    sys.exit(0)

signal.signal(signal.SIGTERM, on_term)
if os.getenv("SLOW_DRAIN") and home.name == "fresh":
    (fixture / "slow-app.pid").write_text(str(os.getpid()))
if home.name == "old":
    assert (home / "layout-version").read_text() == "2\n"
    if os.getenv("CHANGE_OLD"):
        (home / "sentinel").write_text("changed")
    print("refusing data root", flush=True)
else:
    # The first launch always finds an empty root and creates the layout itself. Only verified
    # components may be waiting on the second launch.
    downloads = home / "downloads/sha256"
    if list(home.iterdir()):
        assert (home / "layout-version").read_text() == "3\n" and not (home / "base").exists()
        assert sorted(p.read_bytes() for p in downloads.iterdir()) == [b"deb", b"image", b"zst"]
        with (fixture / "events").open("a") as stream:
            print("seeded", file=stream)
    else:
        (home / "layout-version").write_text("3\n")
        if os.getenv("CRASH_AT_LAYOUT"):
            time.sleep(float(os.environ["CRASH_AT_LAYOUT"]))
            sys.exit(int(os.getenv("CRASH_CODE", "23")))
        if os.getenv("BAD_EXIT_AT_LAYOUT"):
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(23))
        if os.getenv("LATE_FAILURE_AT_LAYOUT"):
            signal.signal(signal.SIGTERM, lambda *_: (print("cchouse: runtime preparation failed: fixture failed while quitting", flush=True), sys.exit(0)))
        if os.getenv("STOP_AT_LAYOUT"):
            while True:
                time.sleep(0.1)
    downloads.mkdir(parents=True, exist_ok=True)
    for body in (b"image", b"deb", b"zst"):
        file = downloads / hashlib.sha256(body).hexdigest()
        if not file.exists() or os.getenv("REDOWNLOAD") in ("all", body.decode()):
            staged = home / "staged"
            staged.write_bytes(body)
            staged.rename(file)
    if os.getenv("FAIL_DOWNLOAD"):
        print("2026-12-11 10:53:09.000 cchouse[1:2] cchouse: runtime preparation failed: " + os.environ["FAIL_DOWNLOAD"], flush=True)
        # The real App keeps running after a failed download and exits 0 on SIGTERM.
        if os.getenv("CRASH_AFTER_FAILURE") == "ABRT":
            os.execv("/bin/sh", ["sh", "-c", "kill -ABRT $$"])
        if os.getenv("CRASH_AFTER_FAILURE"):
            sys.exit(int(os.environ["CRASH_AFTER_FAILURE"]))
        while True:
            time.sleep(0.1)
    if os.getenv("FAIL_SETUP"):
        print("2026-12-11 10:53:09.000 cchouse[1:2] cchouse: runtime preparation failed: fixture source unreachable", flush=True)
        time.sleep(0.35)
        print("  second source: HTTP 404", flush=True)
        print("  snapshot source: timed out", flush=True)
        print("2026-12-11 10:53:09.350 cchouse[1:2] unrelated message", flush=True)
        sys.exit(23)
    if os.getenv("HANG_APP"):
        (fixture / "app.pid").write_text(str(os.getpid()))
        while True:
            time.sleep(0.1)
    if os.getenv("GROUP_CHILD"):
        # Publish the fresh root only once the child handles SIGTERM; an earlier signal kills it unmarked.
        child = subprocess.Popen(
            ["python3", "-c", "import pathlib, signal, sys, time; p = pathlib.Path(sys.argv[1]); signal.signal(signal.SIGTERM, lambda *_: (time.sleep(3), p.write_text('done'), sys.exit(0))); print('ready', flush=True)\nwhile True: time.sleep(0.1)", str(fixture / "child.done")],
            stdout=subprocess.PIPE, text=True)
        assert child.stdout.readline() == "ready\n"
        (fixture / "child.pid").write_text(str(child.pid))
    (home / "layout-version").write_text("3\n")
    base = home / "base"
    base.mkdir()
    raw, efi = b"disk", b"efi"
    (base / "debian13-arm64.raw").write_bytes(raw)
    (base / "debian13-arm64.efi").write_bytes(efi)
    (base / "manifest.json").write_text(json.dumps(dict(
        disk_id="b" * 64, version="13.1.2", disk=dict(sha256=hashlib.sha256(raw).hexdigest()),
        efi=dict(sha256=hashlib.sha256(efi).hexdigest()))))
    (home / "run").mkdir()
    directory = home / "claude-bin/versions/2.1.1"
    directory.mkdir(parents=True)
    (directory / "claude").write_bytes(b"bad" if os.getenv("WRONG_CLAUDE") else b"Claude")
    (home / "claude-bin/current").write_text("2.1.1\n")
while True:
    time.sleep(0.1)
STUB
chmod +x tools/* fixture.app/Contents/MacOS/cchouse
smoke() {
  bash "$ROOT/scripts/release-smoke.sh" "$@"
}
expect_fail() {
  if "$@"; then
    echo "expected failure: $*" >&2
    exit 1
  fi
}
# Omitting --mode runs the full smoke so standalone calls stay safe, and forces CCH_BACKGROUND=1 even if caller set 0.
CCH_BACKGROUND=0 smoke --dmg candidate.dmg --receipt evidence/release-smoke.json >full.out
[ "$(paste -sd ' ' events)" = 'old fresh' ]
[ "$(sort -u attached)" = candidate.dmg ]
grep -Fxq 'PASS empty-root setup produced verified layout 3 media and pinned Claude Code' full.out
[ "$(stat -f %Lp evidence/release-smoke.json)" = 600 ]
python3 - <<'PY'
from pathlib import Path
import hashlib, json
data = json.loads(Path("evidence/release-smoke.json").read_text())
assert data["dmg_sha256"] == hashlib.sha256(Path("candidate.dmg").read_bytes()).hexdigest()
assert data["app_commit"] == "a" * 40
assert data["runtime"] == dict(disk_id="b" * 64, version="13.1.2", guestd_commit="a" * 40)
assert data["kind"] == "packaged-runtime-smoke" and data["mode"] == "full"
assert data["scenarios"] == {"fresh_install": "pass", "layout_2_refusal": "pass"} and data["components"] == "download"
PY
rm events
smoke --mode layout-only --dmg candidate.dmg --receipt evidence/layout-only.json >layout.out
[ "$(paste -sd ' ' events)" = old ]
grep -Fxq 'PASS layout-version=2 refused with original files intact' layout.out
if grep -Fq 'empty-root' layout.out; then exit 1; fi
python3 - <<'PY'
from pathlib import Path
import json
data = json.loads(Path("evidence/layout-only.json").read_text())
assert data["mode"] == "layout-only" and data["scenarios"] == {"layout_2_refusal": "pass"}
PY
smoke --mode full --dmg candidate.dmg --receipt evidence/explicit-full.json >/dev/null
expect_fail smoke --mode quick --dmg candidate.dmg --receipt evidence/bad-mode.json
expect_fail smoke --mode --dmg candidate.dmg --receipt evidence/missing-mode.json
expect_fail env CHANGE_OLD=1 bash "$ROOT/scripts/release-smoke.sh" --mode layout-only --dmg candidate.dmg --receipt evidence/changed-old-layout.json
expect_fail env CHANGE_OLD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/changed-old.json
expect_fail env FAIL_SETUP=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/setup-failed.json 2>setup-failed.err
printf '%s\n' 'runtime preparation failed: fixture source unreachable' \
  '  second source: HTTP 404' '  snapshot source: timed out' \
  'release-smoke: fresh App exited with status 23' >setup-failed.expected
diff -u setup-failed.expected setup-failed.err
expect_fail env WRONG_CLAUDE=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/wrong-claude.json
# Verified components skip only the download. The empty-root launch, installation and every pin still run.
cache="$work/cache/smoke-components"
cached_smoke() { # cached_smoke NAME EXPECTED_SOURCE FLAGS...
  local case_name="$1" want="$2"; shift 2
  rm -f events
  smoke --component-cache "$cache" "$@" --dmg candidate.dmg --receipt "evidence/$case_name.json" >"$case_name.log" 2>&1 ||
    { cat "$case_name.log" >&2; exit 1; }
  python3 -c 'import json, sys; got = json.load(open(sys.argv[1]))["components"]; assert got == sys.argv[2], got' \
    "evidence/$case_name.json" "$want"
  grep -Fxq 'PASS empty-root setup produced verified layout 3 media and pinned Claude Code' "$case_name.log"
  rm "evidence/$case_name.json"
}
mkdir -m 700 "$work/cache"
cached_smoke cache-empty download --cached-components
[ "$(paste -sd ' ' events)" = 'old fresh' ]
[ "$(find "$cache" -type f | wc -l | tr -d ' ')" = 3 ] && [ "$(stat -f %Lp "$cache")" = 700 ]
STOP_AT_LAYOUT=1 cached_smoke cache-hit cache --cached-components
[ "$(paste -sd ' ' events)" = 'old fresh fresh seeded' ]
grep -Fq 'components: verified local cache' cache-hit.log
# Without the caller's word that the pins are unchanged, a complete cache is not used.
cached_smoke cache-not-allowed download
[ "$(paste -sd ' ' events)" = 'old fresh' ]
# An App that downloads again is never reported as cached.
STOP_AT_LAYOUT=1 REDOWNLOAD=all cached_smoke cache-ignored download --cached-components
# One component from the cache is enough to report it, so a changed manifest is still refused.
STOP_AT_LAYOUT=1 REDOWNLOAD=image cached_smoke cache-mixed cache --cached-components
image="$cache/$(printf image | shasum -a 256 | awk '{print $1}')"
printf IMAGE >"$image"
cached_smoke cache-corrupt download --cached-components
[ "$(paste -sd ' ' events)" = 'old fresh' ] && [ "$(cat "$image")" = image ]
rm "$image"
cached_smoke cache-missing download --cached-components
[ "$(paste -sd ' ' events)" = 'old fresh' ] && [ "$(cat "$image")" = image ]
rm "$image"; ln -s "$work/candidate.dmg" "$image"
cached_smoke cache-symlink download --cached-components
chmod 755 "$cache"
cached_smoke cache-public download --cached-components
[ "$(paste -sd ' ' events)" = 'old fresh' ]
chmod 700 "$cache"
printf stale >"$cache/$(printf stale | shasum -a 256 | awk '{print $1}')"
printf note >"$cache/note"
cached_smoke cache-prune download
[ "$(find "$cache" -type f | wc -l | tr -d ' ')" = 4 ] && [ -f "$cache/note" ]
# A cached run fails on a wrong pin exactly like a cold one, and a failed run saves nothing.
WRONG_CLAUDE=1 STOP_AT_LAYOUT=1 expect_fail smoke --component-cache "$cache" --cached-components --dmg candidate.dmg --receipt evidence/cache-wrong.json
rm "$image"
WRONG_CLAUDE=1 expect_fail smoke --component-cache "$cache" --cached-components --dmg candidate.dmg --receipt evidence/cache-wrong.json
[ ! -e "$image" ] && [ ! -e evidence/cache-wrong.json ]
# The launch that creates the layout is judged like the next one, although that one would pass.
cached_smoke cache-refill download
layout_fails() { # layout_fails EXPECTED_RC MESSAGE
  local rc=0
  rm -f events
  smoke --component-cache "$cache" --cached-components --dmg candidate.dmg --receipt evidence/layout-failed.json >layout-failed.log 2>&1 || rc=$?
  [ "$rc" -eq "$1" ] && [ "$(paste -sd ' ' events)" = 'old fresh' ] && [ ! -e evidence/layout-failed.json ] &&
    grep -Fq "$2" layout-failed.log || { echo "failed first launch: rc=$rc, expected $1 and: $2" >&2; cat layout-failed.log >&2; exit 1; }
}
CRASH_AT_LAYOUT=0 layout_fails 1 'layout App exited with status 23'
CRASH_AT_LAYOUT=1 layout_fails 1 'layout App exited with status 23'
CRASH_AT_LAYOUT=1 CRASH_CODE=0 layout_fails 1 'layout did not reach its expected state'
STOP_AT_LAYOUT=1 BAD_EXIT_AT_LAYOUT=1 layout_fails 1 'layout App exited with status 23'
STOP_AT_LAYOUT=1 LATE_FAILURE_AT_LAYOUT=1 layout_fails 1 'runtime preparation failed: fixture failed while quitting'
FAIL_SETUP=1 layout_fails 1 'runtime preparation failed: fixture source unreachable'
FAIL_DOWNLOAD='准备未完成，请重试。 NSURLErrorDomain (-1200)' layout_fails 75 'NSURLErrorDomain (-1200)'
echo 'PASS a first launch that fails after writing its layout never yields a receipt'
echo 'PASS verified components skip only the download; any missing, changed or unsafe cache means a cold one'
# Only an explicit transient download error exits 75, which release.sh may retry; anything else stays a plain failure.
download_fails() {
  local rc=0
  FAIL_DOWNLOAD="$2" smoke --dmg candidate.dmg --receipt evidence/download-failed.json >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$1" ] || { echo "download failure exited $rc, expected $1: $2" >&2; exit 1; }
}
download_fails 75 '准备未完成，请重试。 NSURLErrorDomain (-1200)'
download_fails 75 $'下载未完成，请稍后重试。 a.example（下载中断（-1005））\nb.example（HTTP 503）'
download_fails 1 '准备未完成，请重试。 NSURLErrorDomain (-1202)'
download_fails 1 $'下载未完成，请稍后重试。 a.example（下载中断（-1005））\nb.example（SHA-256 校验失败）'
download_fails 1 $'下载未完成，请稍后重试。 a.example（HTTP 503）\nb.example（HTTP 404）'
download_fails 1 '安装未完成，请重试。 NSURLErrorDomain (-1200)'
# An App that crashes after the same report failed for another reason and is never retried.
CRASH_AFTER_FAILURE=23 download_fails 1 '准备未完成，请重试。 NSURLErrorDomain (-1200)'
CRASH_AFTER_FAILURE=ABRT download_fails 1 '准备未完成，请重试。 NSURLErrorDomain (-1200)'
[ ! -e evidence/download-failed.json ]
echo 'PASS only explicit transient download errors are marked retryable'
# A briefly busy volume is detached on a later try. One that stays busy, or any other error, fails without a receipt.
mkdir "$work/fast"
printf '#!/bin/bash\nexec /bin/sleep 0\n' >"$work/fast/sleep"
chmod +x "$work/fast/sleep"
detach_case() { PATH="$work/fast:$PATH" smoke --mode layout-only --dmg candidate.dmg --receipt "evidence/$1.json" >"$1.log" 2>&1; }
DETACH_RC=16 detach_case detach-busy-once
grep -Fq 'volume is busy, retrying' detach-busy-once.log
[ -f evidence/detach-busy-once.json ]
rm evidence/detach-busy-once.json detach-tried
export DETACH_FOREVER=1
DETACH_RC=16 expect_fail detach_case detach-busy-forever
[ "$(wc -l <detach-tried)" -eq 20 ] # ten tries in the main path and ten in cleanup
rm detach-tried
DETACH_RC=1 expect_fail detach_case detach-error
[ "$(wc -l <detach-tried)" -eq 2 ]
unset DETACH_FOREVER
rm detach-tried
[ ! -e evidence/detach-busy-forever.json ] && [ ! -e evidence/detach-error.json ]
echo 'PASS a busy volume is retried within bounds and never yields a receipt while it stays mounted'
printf 'broken' >fixture.app/Contents/Resources/guest/cch-guestd
expect_fail bash "$ROOT/scripts/release-smoke.sh" --mode layout-only --dmg candidate.dmg --receipt evidence/wrong-guest.json
[ "$(find evidence -type f | sort | paste -sd ' ' -)" = 'evidence/explicit-full.json evidence/layout-only.json evidence/release-smoke.json' ]
printf '%s' "$(printf 'a%.0s' $(seq 1 40))" >fixture.app/Contents/Resources/guest/cch-guestd
echo 'PASS packaged runtime smoke binds digest, guestd, disk identity, mode and its launch scenarios'

# A real read-only UDZO image mounts directly with the system hdiutil.
real_src="$work/real-src"
mkdir -p "$real_src"
cp -R "$work/fixture.app" "$real_src/cchouse.app"
real_dmg="$work/real-candidate.dmg"
/usr/bin/hdiutil create -volname "cchouse-test" -srcfolder "$real_src" -ov -format UDZO "$real_dmg" >/dev/null
PATH="/usr/bin:/bin:/usr/sbin:/sbin" bash "$ROOT/scripts/release-smoke.sh" --mode layout-only --dmg "$real_dmg" --receipt evidence/real.json
[ "$(stat -f %Lp evidence/real.json)" = 600 ]

# SIGTERM cancels smoke promptly and reaps the child App process group.
rm -f "$work/app.pid" "$work/draining" "$work/slow-app.pid" "$work/child.pid" "$work/child.done"
HANG_APP=1 bash -c '
  set -euo pipefail
  work="$1"; root="$2"
  export FIXTURE="$work" PATH="$work/tools:$PATH" RECORD_PID=1
  bash "$root/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/term.json" >"$work/hang.log" 2>&1 &
  spid=$!
  for _ in $(seq 1 150); do [ -s "$work/app.pid" ] && break; sleep 0.1; done
  if [ ! -s "$work/app.pid" ]; then cat "$work/hang.log" >&2; exit 1; fi
  apid="$(cat "$work/app.pid")"
  kill -TERM "$spid"
  set +e; wait "$spid"; rc=$?; set -e
  [ "$rc" -ne 0 ]
  for _ in $(seq 1 30); do kill -0 "$apid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$apid" 2>/dev/null; then exit 1; fi
' _ "$work" "$ROOT"
# SIGTERM during App drain waits/kills App cleanly instead of leaving it alive.
SLOW_DRAIN=1 bash -c '
  set -euo pipefail
  work="$1"; root="$2"
  export FIXTURE="$work" PATH="$work/tools:$PATH"
  bash "$root/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/slow-drain.json" >"$work/slow-drain.log" 2>&1 &
  spid=$!
  for _ in $(seq 1 150); do [ -s "$work/draining" ] && [ -s "$work/slow-app.pid" ] && break; sleep 0.1; done
  if [ ! -s "$work/draining" ] || [ ! -s "$work/slow-app.pid" ]; then cat "$work/slow-drain.log" >&2; exit 1; fi
  apid="$(cat "$work/slow-app.pid")"
  kill -TERM "$spid"
  set +e; wait "$spid"; rc=$?; set -e
  [ "$rc" -ne 0 ]
  if kill -0 "$apid" 2>/dev/null; then exit 1; fi
' _ "$work" "$ROOT"
# Smoke must wait/drain the full App process group even if the leader exits immediately.
GROUP_CHILD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/group-child.json"
[ -f "$work/child.done" ] || { echo "missing child.done" >&2; exit 1; }
[ -s "$work/child.pid" ] || { echo "missing child.pid" >&2; exit 1; }
expect_fail kill -0 "$(cat "$work/child.pid")"
# Counterexample: a smoke that ignores the group must return before the child is done.
mkdir -p "$work/unwaited/scripts"
ln -s "$ROOT/scripts/release-acceptance.py" "$work/unwaited/scripts/"
sed 's/^def pgroup_alive(.*/&\
    return False/' "$ROOT/scripts/release-smoke.sh" >"$work/unwaited/scripts/release-smoke.sh"
rm -f "$work/child.done" "$work/child.pid"
GROUP_CHILD=1 bash "$work/unwaited/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/unwaited.json"
[ ! -f "$work/child.done" ] || { echo "child.done check cannot detect an unwaited child" >&2; exit 1; }
# Let the orphan finish so it cannot write into the next case.
for _ in $(seq 1 300); do kill -0 "$(cat "$work/child.pid")" 2>/dev/null || break; sleep 0.1; done
[ -f "$work/child.done" ] || { echo "unwaited child never finished" >&2; exit 1; }
# Failing process-table query must fail closed and still wait/drain same-group children.
bad_ps="$work/bad-ps"
mkdir -p "$bad_ps"
printf '#!/usr/bin/env bash\nexit 1\n' >"$bad_ps/ps"
chmod +x "$bad_ps/ps"
rm -f "$work/child.done" "$work/child.pid"
GROUP_CHILD=1 PATH="$bad_ps:$PATH" bash "$ROOT/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/group-child-bad-ps.json"
[ -f "$work/child.done" ] || { echo "missing child.done under failing ps" >&2; exit 1; }
[ -s "$work/child.pid" ] || { echo "missing child.pid under failing ps" >&2; exit 1; }
expect_fail kill -0 "$(cat "$work/child.pid")"
echo 'PASS release-smoke mounts the candidate read-only and drains the App on cancellation'
