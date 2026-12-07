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
    claude_code=dict(version="2.1.1", raw_sha256=hashlib.sha256(b"Claude").hexdigest()),
    packages_index=dict(resource="Packages.gz", sha256=hashlib.sha256(b"index").hexdigest()))))
PY
cat >tools/hdiutil <<'STUB'
#!/usr/bin/env bash
set -eu
case "$1" in
  attach)
    [[ "$*" == *" -readonly "* ]]
    while [ "$1" != -mountpoint ]; do shift; done
    cp -R fixture.app "$2/cchouse.app" ;;
  detach) [ -d "$2/cchouse.app" ] ;;
esac
STUB
cat >fixture.app/Contents/MacOS/cchouse <<'STUB'
#!/usr/bin/env python3
import hashlib, json, os, signal, subprocess, sys, time
from pathlib import Path
home = Path(os.environ["CCHOUSE_HOME"])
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
    if os.getenv("EXPECT_SEEDED"):
        want_sha = hashlib.sha256(b"Claude").hexdigest()
        assert (home / "layout-version").read_text() == "3\n"
        assert (home / "downloads/sha256" / want_sha).read_bytes() == b"Claude"
        assert sorted(p.name for p in (home / "downloads/sha256").iterdir()) == [want_sha]
    else:
        assert not list(home.iterdir())
        if os.getenv("WRITE_DOWNLOAD"):
            want_sha = hashlib.sha256(b"Claude").hexdigest()
            dl = home / "downloads/sha256"
            dl.mkdir(parents=True)
            (dl / want_sha).write_bytes(b"Claude")
            (dl / ("f" * 64)).write_bytes(b"unpinned")
    if os.getenv("FAIL_SETUP"):
        print("cchouse: runtime preparation failed: fixture source unreachable", flush=True)
        while True:
            time.sleep(0.1)
    if os.getenv("HANG_APP"):
        (fixture / "app.pid").write_text(str(os.getpid()))
        while True:
            time.sleep(0.1)
    if os.getenv("GROUP_CHILD"):
        child = subprocess.Popen(
            ["python3", "-c", "import pathlib, signal, sys, time; p = pathlib.Path(sys.argv[1]); signal.signal(signal.SIGTERM, lambda *_: (time.sleep(0.5), p.write_text('done'), sys.exit(0)));\nwhile True: time.sleep(0.1)", str(fixture / "child.done")]
        )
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
    if os.getenv("CHANGE_IMAGE"):
        (fixture / "candidate.dmg").write_text("changed")
    (home / "claude-bin/current").write_text("2.1.1\n")
while True:
    time.sleep(0.1)
STUB
chmod +x tools/* fixture.app/Contents/MacOS/cchouse
smoke() {
  bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt "$1"
}
smoke evidence/release-smoke.json
[ "$(paste -sd ' ' events)" = 'old fresh' ]
[ "$(stat -f %Lp evidence/release-smoke.json)" = 600 ]
python3 - <<'PY'
from pathlib import Path
import hashlib, json
data = json.loads(Path("evidence/release-smoke.json").read_text())
assert data["dmg_sha256"] == hashlib.sha256(Path("candidate.dmg").read_bytes()).hexdigest()
assert data["app_commit"] == "a" * 40
assert data["runtime"] == dict(disk_id="b" * 64, version="13.1.2", guestd_commit="a" * 40)
assert data["kind"] == "packaged-runtime-smoke"
assert data["scenarios"] == {"fresh_install": "pass", "layout_2_refusal": "pass"}
PY
expect_fail() {
  if "$@"; then
    echo "expected failure: $*" >&2
    exit 1
  fi
}
expect_fail env CHANGE_OLD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/changed-old.json
expect_fail env FAIL_SETUP=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/setup-failed.json
expect_fail env WRONG_CLAUDE=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/wrong-claude.json
expect_fail env CHANGE_IMAGE=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/changed-image.json
printf 'broken' >fixture.app/Contents/Resources/guest/cch-guestd
expect_fail bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/wrong-guest.json
[ "$(find evidence -type f | wc -l | tr -d ' ')" = 1 ]
echo 'PASS packaged runtime smoke binds digest, guestd, disk identity and both launch scenarios'

# Restore valid guestd fixture for download cache tests.
python3 - <<'PY'
from pathlib import Path
Path("fixture.app/Contents/Resources/guest/cch-guestd").write_bytes(b"a" * 40)
PY
dl_cache="$work/dl-cache"
mkdir -p "$dl_cache/sha256"
chmod 700 "$dl_cache" "$dl_cache/sha256"
CCH_RELEASE_DL_CACHE="$dl_cache" WRITE_DOWNLOAD=1 smoke evidence/cache-write.json >write.out
grep -Fxq 'PASS empty-root setup produced verified layout 3 media and pinned Claude Code' write.out
python3 - <<'PY'
from pathlib import Path
import hashlib
cache = Path("dl-cache/sha256")
want = hashlib.sha256(b"Claude").hexdigest()
assert (cache / want).read_bytes() == b"Claude"
assert not (cache / ("f" * 64)).exists()
(cache / want).write_bytes(b"corrupt")
(cache / ("e" * 64)).write_bytes(b"extra")
PY
# Corrupted/unpinned entries are ignored so fresh stays empty
CCH_RELEASE_DL_CACHE="$dl_cache" smoke evidence/cache-corrupt.json >corrupt.out
grep -Fxq 'PASS empty-root setup produced verified layout 3 media and pinned Claude Code' corrupt.out
# Valid pinned entry is seeded and verified
python3 - <<'PY'
from pathlib import Path
import hashlib
cache = Path("dl-cache/sha256")
(cache / hashlib.sha256(b"Claude").hexdigest()).write_bytes(b"Claude")
PY
CCH_RELEASE_DL_CACHE="$dl_cache" EXPECT_SEEDED=1 smoke evidence/cache-hit.json >hit.out
grep -Fxq 'PASS cache-seeded setup produced verified layout 3 media and pinned Claude Code' hit.out
expect_fail env CCH_RELEASE_DL_CACHE="/tmp/Library/Application Support/cchouse/dl" bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-bad-root.json

# Custom layout-2 caller home, protected payload sha256 root, and symlink child cache guards must refuse without mutating targets.
custom_home="$work/custom-layout2"
mkdir -p "$custom_home"
printf '2\n' >"$custom_home/layout-version"
expect_fail env CCH_RELEASE_CALLER_HOME="$custom_home" CCH_RELEASE_DL_CACHE="$custom_home/dl" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-caller.json
[ ! -e "$custom_home/dl" ]
payload_parent="$work/payload-parent"
mkdir -p "$payload_parent/sha256"
chmod 700 "$payload_parent" "$payload_parent/sha256"
printf '2\n' >"$payload_parent/sha256/layout-version"
expect_fail env CCH_RELEASE_CALLER_HOME="$payload_parent/sha256" CCH_RELEASE_DL_CACHE="$payload_parent" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-payload-protected.json
[ "$(ls -A "$payload_parent/sha256")" = "layout-version" ]
# Case-variant APFS inode alias and unrelated-name legacy cchouse-cli root (front.env + <acct>/instance.env) must be refused intact.
case_home="$work/case-home"
legacy_as="$case_home/Library/Application Support/cchouse"
mkdir -p "$legacy_as/acct"
chmod 700 "$case_home" "$case_home/Library" "$case_home/Library/Application Support" "$legacy_as" "$legacy_as/acct"
printf 'front=vless://example\n' >"$legacy_as/front.env"
printf 'port=1080\n' >"$legacy_as/acct/instance.env"
expect_fail env HOME="$case_home" CCH_RELEASE_CALLER_HOME="$legacy_as" CCH_RELEASE_DL_CACHE="$case_home/Library/Application Support/CCHOUSE/dl" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-case-alias.json
[ ! -e "$legacy_as/dl" ] || { echo "legacy_as dl leaked" >&2; exit 1; }
custom_case="$work/customcaseroot"
mkdir -p "$custom_case"
chmod 700 "$custom_case"
expect_fail env CCH_RELEASE_CALLER_HOME="$custom_case" CCH_RELEASE_DL_CACHE="$work/CUSTOMCASEROOT/dl" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-custom-case.json
[ ! -e "$custom_case/dl" ] || { echo "custom_case dl leaked" >&2; exit 1; }
legacy_unnamed="$work/legacy-unnamed"
mkdir -p "$legacy_unnamed/acct"
chmod 700 "$legacy_unnamed" "$legacy_unnamed/acct"
printf 'front=vless://example\n' >"$legacy_unnamed/front.env"
printf 'port=1080\n' >"$legacy_unnamed/acct/instance.env"
expect_fail env CCH_RELEASE_DL_CACHE="$legacy_unnamed" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-legacy-root.json
expect_fail env CCH_RELEASE_DL_CACHE="$legacy_unnamed/dl" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-legacy-child.json
[ ! -e "$legacy_unnamed/sha256" ] || { echo "legacy_unnamed sha256 leaked" >&2; exit 1; }
[ ! -e "$legacy_unnamed/dl" ] || { echo "legacy_unnamed dl leaked" >&2; exit 1; }
# Also test unrelated legacy root with ONLY <acct>/instance.env (no front.env).
legacy_inst="$work/legacy-inst-only"
mkdir -p "$legacy_inst/acct"
chmod 700 "$legacy_inst" "$legacy_inst/acct"
printf 'port=1080\n' >"$legacy_inst/acct/instance.env"
expect_fail env CCH_RELEASE_DL_CACHE="$legacy_inst/dl" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-legacy-inst.json
[ ! -e "$legacy_inst/dl" ] || { echo "legacy_inst dl leaked" >&2; exit 1; }
sym_target="$work/sym-target"
mkdir -p "$sym_target"
chmod 755 "$sym_target"
sym_cache="$work/dl-sym"
mkdir -p "$sym_cache"
chmod 700 "$sym_cache"
ln -s "$sym_target" "$sym_cache/sha256"
expect_fail env CCH_RELEASE_DL_CACHE="$sym_cache" bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-sym.json
[ "$(stat -f %Lp "$sym_target")" = 755 ]

# Explicit 0500 and 0755 cache directories are refused; default cache bootstraps under isolated HOME.
chmod 500 "$dl_cache"
expect_fail env CCH_RELEASE_DL_CACHE="$dl_cache" bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-0500.json
chmod 755 "$dl_cache"
expect_fail env CCH_RELEASE_DL_CACHE="$dl_cache" bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-bad-perm.json
chmod 700 "$dl_cache"
iso_home="$work/iso-home"
mkdir -p "$iso_home/Library/Caches"
chmod 700 "$iso_home" "$iso_home/Library" "$iso_home/Library/Caches"
env -u CCH_RELEASE_DL_CACHE HOME="$iso_home" WRITE_DOWNLOAD=1 bash "$ROOT/scripts/release-smoke.sh" --dmg candidate.dmg --receipt evidence/cache-default.json
[ "$(stat -f %Lp "$iso_home/Library/Caches/cchouse-gate")" = 700 ]
[ "$(stat -f %Lp "$iso_home/Library/Caches/cchouse-gate/downloads")" = 700 ]
[ "$(stat -f %Lp "$iso_home/Library/Caches/cchouse-gate/downloads/sha256")" = 700 ]

# Staggered concurrent attachment of a real scratch UDZO DMG succeeds without Resource busy.
real_src="$work/real-src"
mkdir -p "$real_src" "$work/real-mnt-l2"
cp -R "$work/fixture.app" "$real_src/cchouse.app"
real_dmg="$work/real-candidate.dmg"
/usr/bin/hdiutil create -volname "cchouse-test" -srcfolder "$real_src" -ov -format UDZO "$real_dmg" >/dev/null
/usr/bin/hdiutil attach "$real_dmg" -readonly -nobrowse -noautoopen -mountpoint "$work/real-mnt-l2" -quiet
PATH="/usr/bin:/bin:/usr/sbin:/sbin" CCH_RELEASE_DL_CACHE=off bash "$ROOT/scripts/release-smoke.sh" --dmg "$real_dmg" --receipt evidence/real-concurrent.json
/usr/bin/hdiutil detach "$work/real-mnt-l2" -quiet

# SIGTERM cancels smoke promptly and reaps the child App process group.
rm -f "$work/app.pid" "$work/draining" "$work/slow-app.pid" "$work/child.pid" "$work/child.done"
HANG_APP=1 bash -c '
  set -euo pipefail
  work="$1"; root="$2"
  export FIXTURE="$work" PATH="$work/tools:$PATH" RECORD_PID=1
  CCH_RELEASE_DL_CACHE=off bash "$root/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/term.json" >"$work/hang.log" 2>&1 &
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
  CCH_RELEASE_DL_CACHE=off bash "$root/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/slow-drain.json" >"$work/slow-drain.log" 2>&1 &
  spid=$!
  for _ in $(seq 1 150); do [ -s "$work/draining" ] && [ -s "$work/slow-app.pid" ] && break; sleep 0.1; done
  if [ ! -s "$work/draining" ] || [ ! -s "$work/slow-app.pid" ]; then cat "$work/slow-drain.log" >&2; exit 1; fi
  apid="$(cat "$work/slow-app.pid")"
  kill -TERM "$spid"
  set +e; wait "$spid"; rc=$?; set -e
  [ "$rc" -eq 143 ] || [ "$rc" -ne 0 ]
  if kill -0 "$apid" 2>/dev/null; then exit 1; fi
' _ "$work" "$ROOT"
# Smoke must wait/drain the full App process group even if the leader exits immediately.
GROUP_CHILD=1 CCH_RELEASE_DL_CACHE=off bash "$ROOT/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/group-child.json"
[ -f "$work/child.done" ] || { echo "missing child.done" >&2; exit 1; }
[ -s "$work/child.pid" ] || { echo "missing child.pid" >&2; exit 1; }
expect_fail kill -0 "$(cat "$work/child.pid")"
# Failing process-table query must fail closed and still wait/drain same-group children.
bad_ps="$work/bad-ps"
mkdir -p "$bad_ps"
printf '#!/usr/bin/env bash\nexit 1\n' >"$bad_ps/ps"
chmod +x "$bad_ps/ps"
rm -f "$work/child.done" "$work/child.pid"
GROUP_CHILD=1 PATH="$bad_ps:$PATH" CCH_RELEASE_DL_CACHE=off bash "$ROOT/scripts/release-smoke.sh" --dmg "$work/candidate.dmg" --receipt "$work/evidence/group-child-bad-ps.json"
[ -f "$work/child.done" ] || { echo "missing child.done under failing ps" >&2; exit 1; }
[ -s "$work/child.pid" ] || { echo "missing child.pid under failing ps" >&2; exit 1; }
expect_fail kill -0 "$(cat "$work/child.pid")"
echo 'PASS release-smoke verified download cache seeding, write-back and safety guards'
