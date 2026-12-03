#!/usr/bin/env bash
# Drive the candidate entry point without booting a VM.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/git" <<'STUB'
#!/usr/bin/env bash
case "$3" in
  rev-parse) printf '%s\n' 1111111111111111111111111111111111111111 ;;
  diff|status) exit 0 ;;
  *) exit 99 ;;
esac
STUB
cat >"$work/bin/hdiutil" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  attach)
    while [ "$1" != -mountpoint ]; do shift; done
    app="$2/cchouse.app/Contents"
    mkdir -p "$app/MacOS" "$app/Resources/bin"
    (umask 077; touch "$app/MacOS/cchouse" "$app/Resources/bin/cch")
    chmod +x "$app/MacOS/cchouse" "$app/Resources/bin/cch"
    /usr/bin/plutil -create xml1 "$app/Info.plist"
    /usr/bin/plutil -insert CCHGitCommit -string "$TEST_APP_COMMIT" "$app/Info.plist"
    ;;
  detach) exit 0 ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$work/bin/git" "$work/bin/hdiutil"
export PATH="$work/bin:$PATH"
printf 'candidate image\n' >"$work/candidate.dmg"
printf '%s\n' 'exit=socks5://fixture:fixture_gate_password@192.0.2.55:1080' >"$work/nodes"
chmod 600 "$work/nodes"
export CCH_GATE_DMG="$work/candidate.dmg"
export CCH_GATE_BASE="$work/absent-base"
export BUILD_COMMIT=1111111111111111111111111111111111111111
export CCH_GATE_NODES="$work/nodes"
for case in blocked failed leaked; do
  CCH_GATE_REPORT_DIR="$work/$case"
  mkdir -m 700 "$CCH_GATE_REPORT_DIR"
  export CCH_GATE_REPORT_DIR
  export TEST_APP_COMMIT="$BUILD_COMMIT"
  export CCH_GATE_LABEL="candidate bench"
  expected=4
  case "$case" in
    failed) TEST_APP_COMMIT=2222222222222222222222222222222222222222; expected=1 ;;
    leaked) CCH_GATE_LABEL=fixture_gate_password; expected=3 ;;
  esac
  rc=0
  bash "$ROOT/scripts/m1-gate.sh" L2 >"$work/$case.log" 2>&1 || rc=$?
  [ "$rc" = "$expected" ] || { cat "$work/$case.log" >&2; exit 1; }
  if [ "$case" = leaked ]; then
    [ ! -e "$CCH_GATE_REPORT_DIR/m1-result.json" ] && [ ! -e "$CCH_GATE_REPORT_DIR/m1-result.md" ]
    continue
  fi
  python3 -I - "$case" "$CCH_GATE_REPORT_DIR" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path
case, directory = sys.argv[1:]
directory = Path(directory)
path = directory / "m1-result.json"
assert path.is_file(), "RED: missing machine-readable candidate result"
assert stat.S_IMODE(path.stat().st_mode) == 0o600
receipt = json.loads(path.read_bytes())
assert receipt["verdict"] == {"blocked": "BLOCKED", "failed": "FAIL"}[case]
assert receipt["levels"] == "L2" and receipt["passes"] == 0
assert receipt["app_commit"] == os.environ["TEST_APP_COMMIT"]
assert receipt["fails"] == int(case == "failed") and receipt["blocked"] == int(case == "blocked")
assert receipt["dmg_sha256"] == hashlib.sha256(Path(os.environ["CCH_GATE_DMG"]).read_bytes()).hexdigest()
report = (directory / "m1-result.md").read_bytes()
assert receipt["report_sha256"] == hashlib.sha256(report).hexdigest()
assert report.decode().splitlines()[-1] == f'- 结果：**{receipt["verdict"]}**'
PY
done
printf 'PASS M1 candidate BLOCKED/FAIL results, mode 0600, final report hash and leak refusal\n'
