#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
for function_name in prepare_host_claude run_l2_claude; do
  awk -v name="$function_name" '$0 ~ "^" name "\\(\\) \\{" {copy=1} copy {print} copy && /^\}$/ {exit}' \
    "$ROOT/scripts/m1-gate.sh"
done > "$work/gate-functions"
. "$work/gate-functions"
declare -F run_l2_claude >/dev/null || { echo 'RED: L2 has no host cache contract'; exit 1; }

# Exercise the gate's actual parser and seed the same share root and media metadata as AccountStore.create.
swiftc -warnings-as-errors "$ROOT/app/Sources/CCHCore/BaseManifest.swift" "$ROOT/scripts/m1-gate-manifest.swift" -o "$work/manifest"
mkdir -p "$work/home/accounts/acct" "$work/share"
cat > "$work/official.json" <<'JSON'
{
  "version": "13.20261202.1208",
  "disk": {"sha256":"30dedee72b04796535041801c1b71ad3a34eadcdb1ed22f4a5aec2cc69c8bc1d","size_bytes":128},
  "efi": {"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
  "built_at": "2026-12-04T00:00:00Z",
  "disk_id": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
}
JSON
"$work/manifest" "$work/official.json" > "$work/metadata"
python3 -I "$ROOT/scripts/m1-gate-kit.py" seed "$work/home" acct "$work/share" offline < "$work/metadata"
python3 -I - "$work/home/accounts/acct/config.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    config = json.load(stream)
assert config["shared_folders"][0]["guest_mount"] == "/home/claude/share/share"
assert config["base_version"] == "13.20261202.1208" and config["base_disk_sha256"].startswith("30dedee7")
PY
sed 's/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/invalid/' \
  "$work/official.json" > "$work/unknown.json"
# The Swift helper reports invalid manifests with a nonzero exit.
if "$work/manifest" "$work/unknown.json" > /dev/null 2>&1; then
  echo 'gate accepted a malformed disk identity' >&2
  exit 1
fi

export WORK="$work"
export SHARE="$work/share"
version=2.3.4
APP="$work/stub-app"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/MacOS/cchouse" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$CCHOUSE_HOME" = "$WORK/cache-prep-home" ]
[ -z "${CCH_LAUNCHED_BY_CLI+x}" ]
[ -s "$CCHOUSE_HOME/base/manifest.json" ]
prepared="$CCHOUSE_HOME/claude-bin"
version=2.3.4
mkdir -p "$prepared/versions/$version"
printf '%s\n' '#!/bin/sh' 'echo "2.3.4 (Claude Code)"' > "$prepared/versions/$version/claude"
chmod +x "$prepared/versions/$version/claude"
printf '{}\n' > "$prepared/versions/$version/manifest.json"
printf '%s\n' "$version" > "$prepared/current"
STUB
chmod +x "$APP/Contents/MacOS/cchouse"
seed_base() { mkdir -p "$2/base" && cp "$1" "$2/base/manifest.json"; }
stop_gate_app() { wait "$APP_PID" 2>/dev/null || true; APP_PID=""; }
# Stub the UI consent boundary for this non-GUI fixture; production still presses the real controls.
confirm_runtime_preparation() { [ "$1" = "$APP_PID" ]; }
[ "$(CCH_LAUNCHED_BY_CLI=1 prepare_host_claude "$work/official.json")" = "$version" ]

pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; }
unshared_cwd_refused() { [ "${TEST_CWD_OK:-1}" = 1 ]; }
# The guest PTY merges stderr into stdout; cch's own cwd hint has a separate stderr.
cch_claude() {
  : > "$WORK/claude.err"
  [ "$2" = --version ] || return 99
  if [ ! -f "$CCHOUSE_HOME/claude-bin/current" ]; then
    printf '%s\r\n' "Localized notice"
    return "${TEST_NO_CACHE_CODE:-69}"
  fi
  if [ "$1" = "$CCHOUSE_HOME" ]; then
    printf "%s\n" "Different cwd copy" > "$WORK/claude.err"
  fi
  if [ "${TEST_WRONG_VERSION:-0}" = 1 ]; then
    echo '1.0.0 (Claude Code)'
  else
    "$CCHOUSE_HOME/claude-bin/versions/$version/claude"
  fi
}
# Translate only the guest mount path to the host fixture.
guest() {
  case "$1" in
    findmnt) [ "$*" = 'findmnt -rn -t virtiofs -o OPTIONS --mountpoint /mnt/cchclaude' ] || return 99
             printf '%s\r\n' "${TEST_MOUNT:-ro},relatime";;
    test) [ "$2" = -x ] && [ -x "$CCHOUSE_HOME/claude-bin/${3#/mnt/cchclaude/}" ];;
    *) return 99;;
  esac
}

for scenario in normal wrong_code writable wrong_version wrong_cwd; do
  CCHOUSE_HOME="$WORK/$scenario"
  mkdir -p "$CCHOUSE_HOME/claude-bin"
  case "$scenario" in
    normal)
      result="$(run_l2_claude "$version")"
      [ "$(grep -c '^PASS ' <<<"$result")" = 5 ]
      ! grep -q '^FAIL ' <<<"$result"
      ;;
    wrong_code)
      result="$(TEST_NO_CACHE_CODE=1 run_l2_claude "$version")"
      grep -q '^FAIL 缺宿主缓存' <<<"$result"
      ;;
    writable)
      result="$(TEST_MOUNT=rw run_l2_claude "$version")"
      grep -q '^FAIL 客机未读到只读' <<<"$result"
      ;;
    wrong_cwd)
      result="$(TEST_CWD_OK=0 run_l2_claude "$version")"
      grep -q '^FAIL 未共享目录' <<<"$result"
      ;;
    wrong_version)
      result="$(TEST_WRONG_VERSION=1 run_l2_claude "$version")"
      [ "$(grep -c '^FAIL cch claude --version ' <<<"$result")" = 2 ]
      ;;
  esac
done

# Refusing UI consent must fail even when the stub has already prepared a cache.
confirm_runtime_preparation() { return 1; }
if prepare_host_claude "$work/official.json" > /dev/null 2>&1; then
  echo 'RED: gate accepted refused preparation consent' >&2; exit 1
fi
confirm_runtime_preparation() { [ "$1" = "$APP_PID" ]; }

# A failed runtime preparation leaves the app running; the gate must stop it at once, not wait 1800s.
WORK="$work/failing"
APP="$work/failing-app"
mkdir -p "$WORK" "$APP/Contents/MacOS"
printf '%s\n' '#!/usr/bin/env bash' '[ -d "$CCHOUSE_HOME" ] || exit 3' \
  'echo "cchouse: runtime preparation failed: 运行环境暂存目录无效"' 'exec sleep 600' \
  > "$APP/Contents/MacOS/cchouse"
chmod +x "$APP/Contents/MacOS/cchouse"
stop_gate_app() { kill -KILL "$APP_PID" 2>/dev/null; wait "$APP_PID" 2>/dev/null || true; APP_PID=""; }
started="$SECONDS"
if prepare_host_claude "" > /dev/null 2> "$work/prep.err"; then
  echo 'RED: gate accepted a failed runtime preparation' >&2; exit 1
fi
(( SECONDS - started < 30 )) || { echo 'RED: gate did not fail fast on runtime preparation failure' >&2; exit 1; }
grep -qx 'm1-gate: runtime preparation failed: 运行环境暂存目录无效' "$work/prep.err" ||
  { echo 'RED: gate did not report the preparation failure' >&2; exit 1; }
# Interrupt only the gate parent while the real confirmation wrapper is waiting.
# The helper and app are local sleepers; no AX permission, VM, download or user data is used.
for function_name in stop_tls stop_gate_app cleanup_work cleanup confirm_runtime_preparation stop_runtime_confirmation prepare_host_claude; do
  awk -v name="$function_name" '$0 ~ "^" name "\\(\\) \\{" {copy=1} copy {print} copy && /^}$/ {exit}' \
    "$ROOT/scripts/m1-gate.sh"
done > "$work/cancel-functions"
mkdir -p "$work/cancel-tools" "$work/cancel-app/Contents/MacOS" "$work/cancel-home"
cat > "$work/cancel-tools/swift" <<'STUB'
#!/usr/bin/env python3
import os,time
from pathlib import Path
Path(os.environ['CONSENT_READY']).write_text(str(os.getpid()))
time.sleep(30)
STUB
printf '%s\n' '#!/bin/sh' 'exec sleep 600' > "$work/cancel-app/Contents/MacOS/cchouse"
chmod +x "$work/cancel-tools/swift" "$work/cancel-app/Contents/MacOS/cchouse"
cat > "$work/cancel-gate" <<'STUB'
#!/bin/bash
set -uo pipefail
. "$CANCEL_FUNCTIONS"
TLS_PID="" APP_PID="" CONFIRM_PID="" DMG_MOUNT=""
safe_rm_work() { :; }
trap cleanup EXIT
trap 'exit 143' TERM
prepare_host_claude ""
STUB
python3 -I - "$work" "$ROOT" <<'PY'
import os,signal,subprocess,sys,time
from pathlib import Path
work,root=map(Path,sys.argv[1:])
env=dict(os.environ,ROOT=str(root),WORK=str(work/'cancel-home'),APP=str(work/'cancel-app'),
         PATH=str(work/'cancel-tools')+':'+os.environ['PATH'],CONSENT_READY=str(work/'consent-ready'),
         CANCEL_FUNCTIONS=str(work/'cancel-functions'))
with (work/'cancel.log').open('w') as log:
    gate=subprocess.Popen(['/bin/bash',str(work/'cancel-gate')],env=env,stdout=log,stderr=log,start_new_session=True)
    helper=None
    try:
        deadline=time.monotonic()+10
        while not (work/'consent-ready').exists():
            if gate.poll() is not None or time.monotonic()>deadline: raise AssertionError('confirmation did not start: '+(work/'cancel.log').read_text())
            time.sleep(.02)
        helper=int((work/'consent-ready').read_text())
        gate.send_signal(signal.SIGTERM)
        try: rc=gate.wait(timeout=3)
        except subprocess.TimeoutExpired: raise AssertionError('gate postponed TERM while awaiting confirmation') from None
        assert rc==143,rc
        try: os.kill(helper,0)
        except ProcessLookupError: pass
        else: raise AssertionError('confirmation helper survived gate cancellation')
    finally:
        if helper:
            try: os.killpg(helper,signal.SIGKILL)
            except ProcessLookupError:
                try: os.kill(helper,signal.SIGKILL)
                except ProcessLookupError: pass
        try: os.killpg(gate.pid,signal.SIGKILL)
        except ProcessLookupError: pass
        gate.wait()
PY
printf 'PASS M1 L2 parser, localized output, missing-cache exit, exact version, stubbed cwd probe, read-only mount and preparation fast-fail\n'
