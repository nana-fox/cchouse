#!/usr/bin/env bash
# scripts/tests/test-m1-gate-secrets.sh — P1-2: node links never reach argv, disk or the report.
# Static checks always; the live run needs the built bundle (app/scripts/build-app.sh) and is skipped without it.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
G="$HERE/scripts/m1-gate.sh"; K="$HERE/scripts/m1-gate-kit.py"
BIN="$HERE/app/build/cchouse.app/Contents/Resources/bin"
T="$(mktemp -d)" || exit 1
SAMPLER="" planted=""
cleanup() {
  if [ -n "$SAMPLER" ]; then
    kill "$SAMPLER" 2>/dev/null
    wait "$SAMPLER" 2>/dev/null
  fi
  if [ -n "$planted" ]; then rm -f -- "$planted"; fi
  rm -rf -- "$T"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
pass=0; failn=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; failn=$((failn + 1)); }
# record_shim → PATH dir whose mktemp is the real one, logging each created path to $T/work-paths;
# own_work_removed: exactly one gate work dir came from this run, and it is gone. Other runs' dirs are ignored.
record_shim() {
  mkdir -p "$T/shim-record"; : >"$T/work-paths"
  printf '#!/bin/bash\np="$(/usr/bin/mktemp "$@")" || exit\nprintf "%%s\\n" "$p" >>%q\nprintf "%%s\\n" "$p"\n' \
    "$T/work-paths" >"$T/shim-record/mktemp"
  chmod +x "$T/shim-record/mktemp"; echo "$T/shim-record"
}
own_work_removed() {
  local w; w="$(grep -E '^(/private)?/tmp/cch-m1-gate\.[A-Za-z0-9]{6}$' "$T/work-paths")" || return 1
  [ "$(printf '%s\n' "$w" | wc -l | tr -d ' ')" = 1 ] && [ ! -e "$w" ] && [ ! -L "$w" ]
}

# Exercise the cleanup assertion even without the built bundle.
planted="$(python3 -I -c '
import os, secrets, sys
work = "/tmp/cch-m1-gate." + secrets.token_hex(3)
os.symlink(sys.argv[1], work)
print(work)
' "$T/missing-work-target")" || exit 1
[ -L "$planted" ] && [ ! -e "$planted" ] || exit 1
printf '%s\n' "$planted" >"$T/work-paths" || exit 1
! own_work_removed && ok || bad "recorded work path still has a dangling symlink"
rm -f -- "$planted" || exit 1
planted=""

# Static: the shell holds no link; xray reads its config from stdin; no raw xray log file.
for needle in EXIT_LINK FRONT_LINK 'SECRETS+=' 'xray-$' 'cfg.raw' 'secret_parts' 'run -c "$'; do
  grep -qF -- "$needle" "$G" && bad "m1-gate.sh still has $needle" || ok
done
grep -q '"run", "-c", "stdin:"' "$K" && ok || bad "kit must start xray with -c stdin:"
grep -q 'os.fdopen(3' "$K" && ok || bad "extra sensitive values arrive on fd 3"
grep -Fqx '  kit seed "$CCHOUSE_HOME" "$acct" "$SHARE" "$mode" <"$WORK/base-metadata.json"' "$G" && ok || bad "seed takes no secret argument"

# Scan failures are never "clean" (Codex gate A re-review): missing / unreadable → exit 2, secret → 1.
printf 'exit=socks5://scanuser:scanpw1234@192.0.2.9:1080\n' >"$T/scan-nodes"
ks() { CCH_GATE_NODES="$T/scan-nodes" python3 -I "$K" leak-scan "$@" >/dev/null 2>&1; echo $?; }
echo clean >"$T/clean.md"; echo "pw scanpw1234" >"$T/dirty.md"; echo x >"$T/locked.md"; chmod 000 "$T/locked.md"
mkdir -p "$T/tree/run"; echo ok >"$T/tree/a.log"
python3 -I -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$T/tree/run/c.sock"
[ "$(ks "$T/clean.md")" = 0 ] && ok || bad "clean report scans 0"
[ "$(ks "$T/dirty.md")" = 1 ] && ok || bad "secret in report scans 1"
[ "$(ks "$T/missing.md")" = 2 ] && ok || bad "missing report must fail the scan"
[ "$(ks "$T/locked.md")" = 2 ] && ok || bad "unreadable report must fail the scan"
[ "$(ks)" = 2 ] && ok || bad "no path must fail the scan"
[ "$(CCH_GATE_NODES= python3 -I "$K" leak-scan "$T/missing.md" >/dev/null 2>&1; echo $?)" = 2 ] && ok || bad "missing report fails even without node secrets"
[ "$(ks "$T/tree")" = 0 ] && ok || bad "sockets inside a scanned tree are skipped, not errors"
echo "ip 203.0.113.77" >"$T/ip.md"
[ "$(CCH_GATE_NODES="$T/scan-nodes" python3 -I "$K" leak-scan "$T/ip.md" --fd3 3< <(printf '203.0.113.77\n') >/dev/null 2>&1; echo $?)" = 1 ] && ok || bad "--fd3 values are scanned"
[ "$(ks "$T/clean.md" 3<"$T/dirty.md")" = 0 ] && ok || bad "an inherited fd 3 without --fd3 is ignored"
chmod 600 "$T/locked.md"
grep -q 'elif \[ "$SCAN" != 0 \]; then' "$G" && grep -q 'cannot write report under' "$G" && ok || bad "gate treats scan/write failure as failure"
# The gate refuses to run when its report cannot be written.
mkdir -p "$T/ro"; chmod 500 "$T/ro"
CCH_GATE_REPORT_DIR="$T/ro/reports" /bin/bash "$G" L9 >/dev/null 2>"$T/ro.err"; rc=$?
[ "$rc" = 1 ] && grep -q "cannot write report" "$T/ro.err" && ok || bad "unwritable report dir → exit 1 (rc=$rc)"
chmod 700 "$T/ro"

if [ ! -x "$BIN/cch-nethelper" ] || [ ! -x "$BIN/xray" ]; then
  echo "m1-gate-secrets: live run skipped (no built bundle)"
else
  PW="gatepw$(openssl rand -hex 10)"; USERN="gateuser$(openssl rand -hex 4)"
  printf 'exit=socks5://%s:%s@192.0.2.55:1080\n' "$USERN" "$PW" >"$T/nodes"; chmod 600 "$T/nodes"
  : >"$T/argv-hits"
  ( while :; do ps -Ao args= 2>/dev/null | grep -F -e "$PW" -e "$USERN" | grep -v grep >>"$T/argv-hits"; sleep 0.05; done ) &
  SAMPLER=$!
  PATH="$(record_shim):$PATH" CCH_GATE_NODES="$T/nodes" CCH_GATE_REPORT_DIR="$T/reports" /bin/bash "$G" L1 >"$T/out" 2>&1; rc=$?
  kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null; SAMPLER=""
  [ "$rc" = 1 ] && ok || bad "unreachable node must fail L1 (rc=$rc)"
  [ ! -s "$T/argv-hits" ] && ok || bad "node credential seen in a process argv"
  R="$(ls "$T"/reports/m1-gate-*.md 2>/dev/null | head -1)"
  [ -n "$R" ] && ! grep -qF -e "$PW" -e "$USERN" "$R" "$T/out" && ok || bad "report/stdout must exist and be secret-free"
  grep -q 'P0 xray-config/启动失败\|P1 第 1 次出口查询失败' "$R" && ok || bad "positive path ran against the fake node"
  own_work_removed && ok || bad "own work dir left behind"
fi
echo "m1-gate-secrets: $pass passed, $failn failed"
[ "$failn" = 0 ]
