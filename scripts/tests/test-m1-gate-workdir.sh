#!/usr/bin/env bash
# scripts/tests/test-m1-gate-workdir.sh — P0: m1-gate.sh must never delete anything but its own
# /tmp/cch-m1-gate.XXXXXX. A failing / lying mktemp must abort with exit 1 before the EXIT trap exists.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; failn=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; failn=$((failn + 1)); }

# A throw-away copy of the repo layout the gate needs, with sentinels that must survive.
REPO="$T/repo"; mkdir -p "$REPO/scripts"
cp "$HERE/scripts/m1-gate.sh" "$HERE/scripts/m1-gate-kit.py" "$REPO/scripts/"
echo keep >"$REPO/SENTINEL"; mkdir -p "$T/victim"; echo keep >"$T/victim/SENTINEL"
ln -s "$T/victim" "$T/victim-link"

# shim NAME 'body' → PATH dir whose mktemp runs body
shim() { mkdir -p "$T/shim-$1"; printf '#!/bin/bash\n%s\n' "$2" >"$T/shim-$1/mktemp"; chmod +x "$T/shim-$1/mktemp"; echo "$T/shim-$1"; }
run_gate() { # run_gate PATHDIR → exit code; cwd is the repo copy (cd "" would land here)
  (cd "$REPO" && PATH="$1:$PATH" CCH_GATE_REPORT_DIR="$T/reports" /bin/bash "$REPO/scripts/m1-gate.sh" Lx >"$T/out" 2>&1); echo $?
}
intact() { [ -f "$REPO/SENTINEL" ] && [ -f "$REPO/scripts/m1-gate.sh" ] && [ -f "$T/victim/SENTINEL" ]; }

for c in "fails:exit 1" "empty:exit 0" "blank:echo" "repo:echo $REPO" "dot:echo ." "root:echo /" \
         "victim:echo $T/victim" "symlink:echo $T/victim-link" "lookalike:echo /tmp/cch-m1-gate.../.." \
         "missing:echo /tmp/cch-m1-gate.ZZZZZZ"; do
  name="${c%%:*}"; body="${c#*:}"
  rc="$(run_gate "$(shim "$name" "$body")")"
  if [ "$rc" = 1 ] && intact && grep -q "nothing was deleted" "$T/out"; then ok; else bad "mktemp $name: rc=$rc"; fi
done

# A symlink planted at a pattern-matching path must not be followed or deleted.
L="/tmp/cch-m1-gate.$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 6)"
ln -s "$T/victim" "$L"
rc="$(run_gate "$(shim planted "echo $L")")"
if [ "$rc" = 1 ] && intact && [ -L "$L" ]; then ok; else bad "planted symlink: rc=$rc"; fi
rm -f "$L"

# Real mktemp: the gate runs (unknown level → exit 2) and removes exactly its own directory.
before="$(ls -d /tmp/cch-m1-gate.* 2>/dev/null | sort)"
rc="$(run_gate /usr/bin)"
after="$(ls -d /tmp/cch-m1-gate.* 2>/dev/null | sort)"
if [ "$rc" = 2 ] && intact && [ "$before" = "$after" ]; then ok; else bad "real mktemp: rc=$rc, leftover dirs"; fi

# Static guards: no bare rm -rf of WORK, trap registered only after validation.
G="$HERE/scripts/m1-gate.sh"
[ "$(grep -c 'rm -rf' "$G")" = 1 ] && grep -q 'if valid_work "$WORK"; then rm -rf -- "$WORK"' "$G" && ok || bad "single guarded rm -rf"
v="$(grep -n 'could not create a private' "$G" | head -1 | cut -d: -f1)"; t="$(grep -n '^trap cleanup EXIT' "$G" | cut -d: -f1)"
[ -n "$v" ] && [ -n "$t" ] && [ "$v" -lt "$t" ] && ok || bad "trap registered after validation"

echo "m1-gate-workdir: $pass passed, $failn failed"
[ "$failn" = 0 ]
