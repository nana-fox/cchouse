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

# Exercise the gate's actual parser and seed the same capabilities as AccountStore.create.
swiftc -warnings-as-errors "$ROOT/app/Sources/CCHCore/BaseManifest.swift" "$ROOT/scripts/m1-gate-manifest.swift" -o "$work/manifest"
mkdir -p "$work/home/accounts/acct" "$work/share"
cat > "$work/official.json" <<'JSON'
{
  "version": "13.20261202.1208",
  "disk": {"sha256":"30dedee72b04796535041801c1b71ad3a34eadcdb1ed22f4a5aec2cc69c8bc1d","size_bytes":128},
  "efi": {"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
  "capabilities": ["share_bind", "netmode_dhcp", "display_scale", "future_test_capability"]
}
JSON
"$work/manifest" "$work/official.json" > "$work/metadata"
python3 -I "$ROOT/scripts/m1-gate-kit.py" seed "$work/home" acct "$work/share" offline < "$work/metadata"
python3 -I - "$work/home/accounts/acct/config.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    config = json.load(stream)
assert config["guest_capabilities"] == ["claude_cache", "display_scale", "netmode_dhcp", "share_bind"]
assert config["base_version"] == "13.20261202.1208" and config["base_disk_sha256"].startswith("30dedee7")
PY
sed 's/30dedee72b04796535041801c1b71ad3a34eadcdb1ed22f4a5aec2cc69c8bc1d/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/' \
  "$work/official.json" > "$work/unknown.json"
# The Swift helper reports invalid manifests with a nonzero exit.
if "$work/manifest" "$work/unknown.json" > /dev/null 2>&1; then
  echo 'gate accepted a base missing claude_cache' >&2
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
[ "$(CCH_LAUNCHED_BY_CLI=1 prepare_host_claude "$work/official.json")" = "$version" ]

pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; }
# Take stderr from the wrapper's fail-closed branch, then exercise the gate's matcher.
missing_prompt="$(awk '/CCH_ALLOW_VM_CLAUDE_INSTALL.*!= 1/ { found = 1 }
  found && /^  echo / { sub(/^  echo \047/, ""); sub(/\047 >&2$/, ""); print; exit }' \
  "$ROOT/guest-image/files/claude")"
[ -n "$missing_prompt" ]
# cch's real home-directory notice tail, so a stale gate hint turns this test red.
home_tail="$(sed -n 's/^ *let tail = "\(.*\)"$/\1/p' "$ROOT/app/Sources/CCHCore/AttachCwd.swift")"
[ -n "$home_tail" ]
# The guest PTY merges stderr into stdout; cch's own cwd hint has a separate stderr.
cch_claude() {
  : > "$WORK/claude.err"
  [ "$2" = --version ] || return 99
  if [ ! -f "$CCHOUSE_HOME/claude-bin/current" ]; then
    printf '%s\r\n' "$missing_prompt"
    return "${TEST_NO_CACHE_CODE:-69}"
  fi
  if [ "$1" = "$CCHOUSE_HOME" ]; then
    printf '「%s」与 cchouse 数据目录（内有节点密钥）重叠，任何情况下都不能共享；%s\n' "$1" "$home_tail" > "$WORK/claude.err"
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

for scenario in normal wrong_code writable wrong_version; do
  CCHOUSE_HOME="$WORK/$scenario"
  mkdir -p "$CCHOUSE_HOME/claude-bin"
  case "$scenario" in
    normal)
      result="$(run_l2_claude "$version")"
      [ "$(grep -c '^PASS ' <<<"$result")" = 4 ]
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
    wrong_version)
      result="$(TEST_WRONG_VERSION=1 run_l2_claude "$version")"
      [ "$(grep -c '^FAIL cch claude --version ' <<<"$result")" = 2 ]
      ;;
  esac
done
printf 'PASS M1 L2 parser, missing-cache exit/prompt, exact version, cwd hints and read-only mount\n'
