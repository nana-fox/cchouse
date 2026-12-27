#!/usr/bin/env bash
# The disk soak passes only when its log proves that the power went off mid-write. No VM: cchimg is a stub.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/cch-soak-test.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/guest-image/tests" "$work/guest-image/tool" "$work/bin" "$work/base"
cp "$ROOT/guest-image/tests/soak-disk.sh" "$work/guest-image/tests/"
touch "$work/base/debian13-arm64.raw" "$work/base/debian13-arm64.efi"
cat >"$work/bin/swift" <<'EOF'
#!/bin/sh
case "$*" in *--show-bin-path*) dirname "$0" ;; *) echo built ;; esac
EOF
cat >"$work/bin/codesign" <<'EOF'
#!/bin/sh
exit 0
EOF
# clonefile needs APFS.
cat >"$work/bin/cp" <<'EOF'
#!/bin/sh
[ "$1" = -c ] && shift
exec /bin/cp "$@"
EOF
cat >"$work/bin/cchimg" <<'EOF'
#!/bin/sh
sed 's/^/[2026-01-01T00:00:00Z] [vm1.r1] /' "$FAKE_LOG"
exit "$FAKE_STATUS"
EOF
chmod 700 "$work"/bin/*

START='SOAK-WRITER-START n=4' CUT='FORCED POWER-OFF' DONE='SOAK-WRITER-DONE n=9'
VERIFY='SOAK-VERIFY files=9 checksum_rc=0 kernel_errors=no'
soak() { # soak NAME EXPECTED STATUS LINE...
  local name="$1" expected="$2" status="$3" rc=0; shift 3
  printf '%s\n' 'boot 1 (write)' "$@" 'verify exit=0' >"$work/log"
  FAKE_LOG="$work/log" FAKE_STATUS="$status" PATH="$work/bin:$PATH" \
    bash "$work/guest-image/tests/soak-disk.sh" -n 1 -r 1 --base "$work/base" >"$work/out" 2>&1 || rc=$?
  local last='^PASS: 1 forced'
  if [ "$expected" != 0 ]; then last='^FAIL: 1 of 1 runs'; fi
  if [ "$rc" != "$expected" ] || ! grep -q "$last" "$work/out"; then
    echo "FAIL: $name exited $rc instead of $expected" >&2; cat "$work/out" >&2; exit 1
  fi
  echo "PASS: $name"
}
soak 'write, cut, verify' 0 0 "$START" 'SOAK-WRITER n=5' "$CUT" "$VERIFY"
soak 'failed verification' 1 1 "$START" "$CUT" "$VERIFY"
soak 'cut before the writing started' 1 0 "$CUT" "$START" "$VERIFY"
soak 'writing never started' 1 0 "$CUT" "$VERIFY"
soak 'writing finished before the cut' 1 0 "$START" "$DONE" "$CUT" "$VERIFY"
soak 'writing finished during the cut' 1 0 "$START" "$CUT" "$DONE" "$VERIFY"
soak 'no cut' 1 0 "$START" "$VERIFY"
soak 'no verification' 1 0 "$START" "$CUT"
soak 'verified before the cut' 1 0 "$START" "$VERIFY" "$CUT"
soak 'two cuts' 1 0 "$START" "$CUT" "$CUT" "$VERIFY"
soak 'nothing new written' 1 0 'SOAK-WRITER-START n=9' "$CUT" "$VERIFY"
soak 'end of the writing known only after the restart' 1 0 "$START" "$CUT" "$DONE (before the power cut)" "$VERIFY"

for option in '-r|5 ' '-n|1+1' '-r|0' '-k|' '-w|-5'; do
  rc=0
  PATH="$work/bin:$PATH" bash "$work/guest-image/tests/soak-disk.sh" "${option%%|*}" "${option#*|}" --base "$work/base" \
    >"$work/out" 2>&1 || rc=$?
  if [ "$rc" != 2 ] || grep -q PASS "$work/out"; then
    echo "FAIL: option '$option' exited $rc" >&2; cat "$work/out" >&2; exit 1
  fi
done
echo 'PASS: invalid numbers are refused'
