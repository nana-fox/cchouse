#!/usr/bin/env bash
# Disk durability soak: N concurrent VMs (APFS clones of the golden image, cchouse's .cached + .fsync disk mode,
# isolated socketpair NIC with no network exit) write fsync'd files, get FORCE powered off mid-write, reboot, and verify that every
# fsync-acknowledged file is intact and the kernel logged no ext4 / I/O errors. Repeats for R rounds.
# A run counts only if its log shows the cut between the start of the writing and the verification.
#
#   guest-image/tests/soak-disk.sh [-n VMS] [-r ROUNDS] [-w WRITE_SECS] [-k KILL_AFTER_SECS] [--base DIR]
#
# Defaults: 3 VMs × 5 rounds, write 120 s, cut power 45-64 s into the writing. Needs a built golden image
# (base/debian13-arm64.{raw,efi}) with cch-guestd (the harness drives it over vsock 1025).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
N=3; R=5; W=120; K=45
BASE="${CCHOUSE_HOME:-$HOME/Library/Application Support/cchouse}/base"
while [ $# -gt 0 ]; do
  case "$1" in
    -n) N="$2"; shift 2 ;; -r) R="$2"; shift 2 ;; -w) W="$2"; shift 2 ;; -k) K="$2"; shift 2 ;;
    --base) BASE="$2"; shift 2 ;; *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
for value in "$N" "$R" "$W" "$K"; do
  case "$value" in '' | *[!0-9]* | 0*) echo "not a positive whole number: '$value'" >&2; exit 2 ;; esac
done
[ -f "$BASE/debian13-arm64.raw" ] || { echo "no golden image in $BASE (run guest-image/build.sh)" >&2; exit 1; }

(cd "$HERE/tool" && swift build -c release --arch arm64 2>&1 | tail -1)
TOOL="$(cd "$HERE/tool" && swift build -c release --arch arm64 --show-bin-path)/cchimg"
codesign --force --sign - --entitlements "$HERE/tool/cchimg.entitlements" "$TOOL"

# Exit 0 alone does not prove that the power went off mid-write.
cut_mid_write() { # cut_mid_write LOG
  awk '
    function number(text) { sub(/.*=/, "", text); return text + 0 }
    / SOAK-WRITER-START n=[0-9]+$/ { if (step++ != 0) bad = 1; before = number($0) }
    / FORCED POWER-OFF$/ { if (step++ != 1) bad = 1 }
    / SOAK-WRITER-DONE / { bad = 1 }
    / SOAK-VERIFY files=[0-9]+ / {
      if (step++ != 2) bad = 1
      match($0, /files=[0-9]+/); after = number(substr($0, RSTART, RLENGTH))
    }
    END { exit !(step == 3 && !bad && after > before) }
  ' "$1"
}

RUN="$HERE/.cache/soak-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN"
echo "soak: $N VMs × $R rounds, write ${W}s, power cut at ~${K}s → $RUN"
for i in $(seq 1 "$N"); do
  # clonefile, exactly like account creation.
  cp -c "$BASE/debian13-arm64.raw" "$RUN/vm$i.raw"
  cp -c "$BASE/debian13-arm64.efi" "$RUN/vm$i.efi"
done

fail=0 passed=0
for r in $(seq 1 "$R"); do
  echo "== round $r/$R"
  pids=()
  for i in $(seq 1 "$N"); do
    # Stagger the cut per VM so they don't all die at the same instant.
    k=$(( K + (RANDOM % 20) ))
    "$TOOL" soak --tag "vm$i.r$r" --disk "$RUN/vm$i.raw" --efi "$RUN/vm$i.efi" --serial-log "$RUN/vm$i.serial.log" \
      --write-secs "$W" --kill-after "$k" > "$RUN/vm$i.r$r.log" 2>&1 &
    pids+=($!)
  done
  for idx in "${!pids[@]}"; do
    i=$((idx + 1))
    ok=yes
    if ! wait "${pids[$idx]}"; then ok=no
    elif ! cut_mid_write "$RUN/vm$i.r$r.log"; then
      ok=no
      echo "  vm$i: the log does not show new files written, then the power cut, then the verification"
    fi
    if [ "$ok" = yes ]; then
      passed=$((passed + 1))
      echo "  vm$i: OK  $(grep -ao 'SOAK-VERIFY.*' "$RUN/vm$i.r$r.log" | tail -n1)"
    else
      fail=$((fail + 1))
      echo "  vm$i: FAIL (see $RUN/vm$i.r$r.log)"; tail -n 15 "$RUN/vm$i.r$r.log" | sed 's/^/    /'
    fi
  done
done

if [ "$fail" -eq 0 ] && [ "$passed" -eq "$((N * R))" ]; then
  echo "PASS: $passed forced power-offs, all fsync'd data intact"
  rm -f "$RUN"/vm*.raw "$RUN"/vm*.efi
  exit 0
fi
echo "FAIL: $fail of $((N * R)) runs; disks kept in $RUN for inspection"
exit 1
