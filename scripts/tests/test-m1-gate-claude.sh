#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
for function_name in prepare_host_claude run_l2_claude run_l2_vm; do
  awk -v name="$function_name" '$0 ~ "^" name "\\(\\) \\{" {copy=1} copy {print} copy && /^\}$/ {exit}' \
    "$ROOT/scripts/m1-gate.sh"
done > "$work/gate-functions"
. "$work/gate-functions"
declare -F run_l2_claude >/dev/null || { echo 'RED: L2 has no host cache contract'; exit 1; }

# Exercise the gate's actual parser and seed the same share root and media metadata as AccountStore.create.
swiftc -warnings-as-errors "$ROOT/app/Sources/CCHCore/BaseManifest.swift" "$ROOT/scripts/m1-gate-manifest.swift" -o "$work/manifest"
mkdir -p "$work/home/secrets" "$work/share"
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
for mode in offline host_direct fixed_node; do
  acct="acct-$mode"
  mkdir -p "$work/home/accounts/$acct"
  CCH_GATE_NODES="" python3 -I "$ROOT/scripts/m1-gate-kit.py" seed "$work/home" "$acct" "$work/share" "$mode" < "$work/metadata"
  python3 -I - "$work/home/accounts/$acct/config.json" "$work/metadata" "$mode" "$work/home/secrets/$acct.json" <<'PY'
import json
import os
import sys
with open(sys.argv[1]) as stream:
    config = json.load(stream)
with open(sys.argv[2]) as stream:
    metadata = json.load(stream)
mode = sys.argv[3]
secret_path = sys.argv[4]
assert config["network"]["mode"] == mode
assert config["shared_folders"][0]["guest_mount"] == "/home/claude/share/share"
assert config["base_version"] == metadata["base_version"] == "13.20261202.1208"
assert config["base_disk_sha256"] == metadata["base_disk_sha256"]
assert config["base_disk_sha256"].startswith("30dedee7")
assert config["base_disk_id"] == metadata["disk_id"]
assert os.path.exists(secret_path) == (mode == "fixed_node")
PY
done
sed 's/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/invalid/' \
  "$work/official.json" > "$work/unknown.json"
# The Swift helper reports invalid manifests with a nonzero exit.
if "$work/manifest" "$work/unknown.json" > /dev/null 2>&1; then
  echo 'gate accepted a malformed disk identity' >&2
  exit 1
fi
python3 -I - "$work/official.json" "$work/missing-disk-id.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as src:
    data = json.load(src)
data.pop("disk_id")
with open(sys.argv[2], "w") as dst:
    json.dump(data, dst)
PY
if "$work/manifest" "$work/missing-disk-id.json" > /dev/null 2>&1; then
  echo 'gate accepted a manifest missing disk_id' >&2
  exit 1
fi
python3 -I - "$work/metadata" "$work/metadata-missing-disk-id.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as src:
    data = json.load(src)
data.pop("disk_id")
with open(sys.argv[2], "w") as dst:
    json.dump(data, dst)
PY
mkdir -p "$work/home/accounts/acct-missing"
if CCH_GATE_NODES="" python3 -I "$ROOT/scripts/m1-gate-kit.py" seed "$work/home" acct-missing "$work/share" offline < "$work/metadata-missing-disk-id.json" > /dev/null 2>&1; then
  echo 'gate seed accepted metadata missing disk_id' >&2
  exit 1
fi
if [ -e "$work/home/accounts/acct-missing/config.json" ]; then
  echo 'gate seed wrote config.json despite missing disk_id' >&2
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
printf '%s\n' "${CCH_BACKGROUND-unset}" > "$WORK/prep-bg.txt"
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
[ "$(unset CCH_BACKGROUND; CCH_LAUNCHED_BY_CLI=1 prepare_host_claude "$work/official.json")" = "$version" ]
[ "$(cat "$WORK/prep-bg.txt")" = 1 ] || { echo "RED: prepare_host_claude expected default CCH_BACKGROUND=1, got $(cat "$WORK/prep-bg.txt")" >&2; exit 1; }
rm -rf "$WORK/cache-prep-home" "$WORK/prep-bg.txt"
[ "$(CCH_BACKGROUND=0 CCH_LAUNCHED_BY_CLI=1 prepare_host_claude "$work/official.json")" = "$version" ]
[ "$(cat "$WORK/prep-bg.txt")" = 0 ] || { echo "RED: prepare_host_claude expected override CCH_BACKGROUND=0, got $(cat "$WORK/prep-bg.txt")" >&2; exit 1; }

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

# run_l2_vm must also default CCH_BACKGROUND=1 while allowing explicit caller override.
VM_WORK="$work/vm-bg"
APP="$work/vm-bg-app"
mkdir -p "$VM_WORK" "$APP/Contents/MacOS"
cat > "$APP/Contents/MacOS/cchouse" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${CCH_BACKGROUND-unset}" > "$WORK/vm-bg.txt"
exit 0
STUB
chmod +x "$APP/Contents/MacOS/cchouse"
seed_account() { mkdir -p "$CCHOUSE_HOME/accounts/$1"; printf '{}\n' > "$CCHOUSE_HOME/accounts/$1/config.json"; }
jget() { printf '\n'; }
ACCT="gate01" ACCT_OFF="gate02" ACCT_NAT="gate03" DMG_SHA=""
for bg_case in default override; do
  WORK="$VM_WORK/$bg_case"
  CCHOUSE_HOME="$WORK/home"
  mkdir -p "$WORK"
  if [ "$bg_case" = default ]; then
    (unset CCH_BACKGROUND; run_l2_vm "$work/official.json" "$version" >/dev/null 2>&1 || true)
    [ "$(cat "$WORK/vm-bg.txt")" = 1 ] || { echo "RED: run_l2_vm expected default CCH_BACKGROUND=1, got $(cat "$WORK/vm-bg.txt" 2>/dev/null)" >&2; exit 1; }
  else
    (CCH_BACKGROUND=0 run_l2_vm "$work/official.json" "$version" >/dev/null 2>&1 || true)
    [ "$(cat "$WORK/vm-bg.txt")" = 0 ] || { echo "RED: run_l2_vm expected override CCH_BACKGROUND=0, got $(cat "$WORK/vm-bg.txt" 2>/dev/null)" >&2; exit 1; }
  fi
done
printf 'PASS M1 L2 parser, localized output, missing-cache exit, exact version, stubbed cwd probe, read-only mount, background default/override and preparation fast-fail\n'
