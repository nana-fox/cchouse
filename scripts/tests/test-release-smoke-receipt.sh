#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir -p evidence tools fixture.app/Contents/MacOS
chmod 700 evidence
printf 'candidate image\n' >candidate.dmg
printf 'current official\n' >current
printf 'previous official\n' >previous
export FIXTURE="$work" PATH="$work/tools:$PATH"
python3 - <<'PY'
import hashlib, plistlib
from pathlib import Path
for version, file, plist in (("2.0.0", "current", "fixture.app/Contents/Info.plist"),
                             ("1.0.0", "previous", "previous.plist")):
    url = f"https://github.com/nana-fox/cchouse/releases/download/v{version}/cchouse-base-v{version}-arm64.tar.zst"
    Path(plist).write_bytes(plistlib.dumps(dict(CCHBaseURL=url, CCHBaseVersion=version, CCHGitCommit="a" * 40,
        CCHBaseSHA256=hashlib.sha256(Path(file).read_bytes()).hexdigest())))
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
cat >tools/curl <<'STUB'
#!/usr/bin/env bash
set -eu
while [ "$1" != --output ]; do shift; done
case "$3" in
  */v2.0.0/*) cp current "$2" ;;
  */v1.0.0/*) cp previous "$2" ;;
  *) exit 99 ;;
esac
STUB
cat >fixture.app/Contents/MacOS/cchouse <<'STUB'
#!/usr/bin/env bash
set -eu
[ "$1" = --release-base-smoke ]
case "$3" in
  fresh) cmp current "$2"; echo 'PASS clean base install: 2.0.0' ;;
  previous) cmp current "$2"; cmp previous "$4"
    [ "$5" = "$(shasum -a 256 <previous | cut -d' ' -f1)" ] && [ "$6" = 1.0.0 ]
    [ "${FAIL_PREVIOUS:-0}" = 0 ]
    if [ "${CHANGE_IMAGE:-0}" = 1 ]; then echo changed >>candidate.dmg; fi
    echo 'PASS previous official base: updated' ;;
  *) exit 99 ;;
esac
printf '%s\n' "$3" >>"$FIXTURE/events"
STUB
chmod +x tools/* fixture.app/Contents/MacOS/cchouse
smoke() {
  bash "${TEST_RELEASE_SMOKE_SCRIPT:-$ROOT/scripts/release-smoke.sh}" --dmg candidate.dmg --previous-plist previous.plist --receipt "$1"
}
smoke evidence/release-smoke.json
[ "$(paste -sd ' ' events)" = 'fresh previous' ]
[ "$(stat -f %Lp evidence/release-smoke.json)" = 600 ]
python3 - <<'PY'
from pathlib import Path
import hashlib, json
data = json.loads(Path("evidence/release-smoke.json").read_text())
assert data["dmg_sha256"] == hashlib.sha256(Path("candidate.dmg").read_bytes()).hexdigest()
assert data["app_commit"] == "a" * 40
assert data["kind"] == "official-base-installer-model-smoke"
assert data["scenarios"] == {"fresh_base_install": "pass", "previous_official_base": "updated"}
for label, name, version in (("base", "current", "2.0.0"), ("previous_base", "previous", "1.0.0")):
    assert data[label] == {"archive_sha256": hashlib.sha256(Path(name).read_bytes()).hexdigest(), "version": version}
PY
if FAIL_PREVIOUS=1 smoke evidence/failed.json; then
  echo 'expected smoke failure' >&2
  exit 1
fi
[ ! -e evidence/failed.json ]
if CHANGE_IMAGE=1 smoke evidence/changed.json; then
  echo 'expected smoke failure' >&2
  exit 1
fi
[ ! -e evidence/changed.json ]
: >events
printf 'corrupt\n' >>previous
if smoke evidence/corrupt.json; then
  echo 'expected smoke failure' >&2
  exit 1
fi
[ ! -e evidence/corrupt.json ] && [ ! -s events ]
echo 'PASS stubbed mounts, downloads and App smoke verify archive pins, receipt and error handling'
