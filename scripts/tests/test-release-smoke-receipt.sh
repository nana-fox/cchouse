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
import hashlib, json, os, signal, sys, time
from pathlib import Path
home = Path(os.environ["CCHOUSE_HOME"])
fixture = Path(os.environ["FIXTURE"])
with (fixture / "events").open("a") as stream:
    print(home.name, file=stream)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
if home.name == "old":
    assert (home / "layout-version").read_text() == "2\n"
    if os.getenv("CHANGE_OLD"):
        (home / "sentinel").write_text("changed")
    print("refusing data root", flush=True)
else:
    assert not list(home.iterdir())
    if os.getenv("FAIL_SETUP"):
        print("cchouse: runtime preparation failed: fixture source unreachable", flush=True)
        while True:
            time.sleep(0.1)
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
! CHANGE_OLD=1 smoke evidence/changed-old.json
! FAIL_SETUP=1 smoke evidence/setup-failed.json
! WRONG_CLAUDE=1 smoke evidence/wrong-claude.json
! CHANGE_IMAGE=1 smoke evidence/changed-image.json
printf 'broken' >fixture.app/Contents/Resources/guest/cch-guestd
! smoke evidence/wrong-guest.json
[ "$(find evidence -type f | wc -l | tr -d ' ')" = 1 ]
echo 'PASS packaged runtime smoke binds digest, guestd, disk identity and both launch scenarios'
