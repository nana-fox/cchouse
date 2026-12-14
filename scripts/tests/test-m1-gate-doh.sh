#!/usr/bin/env bash
# Exercise only L1 D1 with the gate's reporting and public-ipv4 check, never a live helper.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KIT="$ROOT/scripts/m1-gate-kit.py"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
BIN="$WORK/bin"
REPORT="$WORK/report"
{
  sed -n '/^log() {/,/^# Category counts/p' "$ROOT/scripts/m1-gate.sh"
  echo 'run_d1() {'
  awk '/### resolve-dial-ip/ {copy=1; next} /203\.0\.113\.9/ {exit} copy' "$ROOT/scripts/m1-gate.sh"
  echo '}'
} >"$WORK/d1.sh"
. "$WORK/d1.sh"

timeout_run() {
  [ "$*" = "30 $BIN/cch-nethelper resolve-dial-ip" ] &&
    [ "$(cat)" = '{"host":"dns.google","timeout_ms":8000}' ] || return 99
  if [ "$status" != 0 ]; then printf '%s\n' '{"error_code":"PRIVATE_STDERR"}' >&2; fi
  printf '%s' "$response"
  return "$status"
}

errors=0
check() {
  local name="$1" response="$2" status="$3" expected="$4" PASSES=0 FAILS=0
  : >"$REPORT"
  if ! run_d1 >"$WORK/output" 2>&1 || [ "$PASSES:$FAILS" != "$5" ] || ! grep -Fq "$expected" "$REPORT" ||
     ! cmp -s "$REPORT" "$WORK/output" || grep -Eq 'PRIVATE|8\.8\.8\.8|10\.0\.0\.1|198\.18\.0\.1|dns\.google' "$REPORT"; then
    echo "FAIL D1 $name" >&2
    errors=$((errors + 1))
  fi
}

good='{"host":"dns.google","ip":"8.8.8.8","source":"google_doh"}'
for source in google_doh cloudflare_doh alidns_doh dnspod_doh; do
  check "$source" "${good/google_doh/$source}" 0 "$source" 1:0
done
check unknown "${good/google_doh/PRIVATE_doh}" 0 source 0:1
check missing '{"host":"dns.google","ip":"8.8.8.8"}' 0 source 0:1
check suffix '{"host":"dns.google","ip":"8.8.8.8","source":"google_doh\n"}' 0 source 0:1
check wrong-host "${good/dns.google/PRIVATE}" 0 host 0:1
check missing-ip '{"host":"dns.google","source":"google_doh"}' 0 'ip 字段' 0:1
check invalid-ip "${good/8.8.8.8/PRIVATE}" 0 'ip 字段' 0:1
check private "${good/8.8.8.8/10.0.0.1}" 0 'ip 字段' 0:1
check fake-ip "${good/8.8.8.8/198.18.0.1}" 0 'ip 字段' 0:1
check ipv6 "${good/8.8.8.8/2606:4700:4700::1111}" 0 'ip 字段' 0:1
check nonzero "$good" 7 '退出码 7' 0:1
check tool-error '' 1 '退出码 1' 0:1
check invalid 'PRIVATE_STDOUT' 0 JSON 0:1
check empty '' 0 JSON 0:1
check array '[]' 0 JSON 0:1
[ "$errors" = 0 ]
echo 'PASS L1 D1 fixed DoH sources, failure fields and private output'
