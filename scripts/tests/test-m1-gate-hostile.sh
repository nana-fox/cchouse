#!/usr/bin/env bash
# Issue #5: fake the two network paths, not the gate's egress classification.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
if [ "${CCH_HOSTILE:-0}" = 1 ]; then
  mkdir "$work/含空格 的目录"
  work_area="$work/含空格 的目录"
else
  work_area="$work"
fi
export TMPDIR="$work_area/tmp"
mkdir -p "$TMPDIR" "$work_area/bin"
export PATH="$work_area/bin:$PATH"
export http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy" all_proxy="$ALL_PROXY"
export no_proxy=example.com NO_PROXY=example.com

cat >"$work_area/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  if [ "$1" = --noproxy ] && [ "${2:-}" = '*' ]; then bypass=yes; fi
  shift
done
if [ "${bypass:-no}" != yes ]; then
  printf '8.8.8.8\n' # fixture for the proxy's different exit
  exit
fi
for var in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY; do
  if [ -n "${!var+x}" ]; then exit 90; fi
done
[ "${FAKE_NO_DIRECT:-0}" != 1 ] || exit 7
printf '1.1.1.1\n'
SH
chmod +x "$work_area/bin/curl"

# Load the actual functions without booting a VM or touching the user's data directory.
# Top-level function terminators in m1-gate.sh sit at column one.
for function_name in host_exit_ip run_l2_host_direct guest_cut_off; do
  awk -v name="$function_name" '$0 ~ "^" name "\\(\\) \\{" {copy=1} copy {print} copy && /^\}$/ {exit}' \
    "$ROOT/scripts/m1-gate.sh"
done >"$work_area/gate-functions"
. "$work_area/gate-functions"

kit() { python3 -I "$ROOT/scripts/m1-gate-kit.py" "$@"; }
log() { :; }
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; }
blocked() { printf 'BLOCKED %s\n' "$*"; }
timeout_run() { :; }
list_state() { printf '%s\n' "${FAKE_PHASE:-online}"; }
guest_on() {
  case "$*" in
    *"ip -4"*) printf '10.98.1.10\n' ;;
    *curl*) printf '%s\n' "${FAKE_GUEST_EXIT-1.1.1.1}" ;;
  esac
}
ACCT_NAT=fixture
WORK="$work_area"
BIN="$work_area/bin"
SENSITIVE=()
HOST_EXIT_URL=https://api.ipify.org

if [ "$(host_exit_ip)" != 1.1.1.1 ]; then
  echo 'RED Issue #5: host_exit_ip used the proxy fixture instead of the direct fixture' >&2
  exit 1
fi
[ "$https_proxy" = http://127.0.0.1:9 ] # the caller's environment was not changed
result="$(run_l2_host_direct "$(host_exit_ip)")"
if ! grep -q '^PASS .*经本机网络出网' <<<"$result" || grep -q '^\(FAIL\|BLOCKED\)' <<<"$result"; then
  echo 'Issue #5: equivalent VZNAT/host egress did not pass' >&2
  exit 1
fi
result="$(FAKE_PHASE=offline run_l2_host_direct "$(host_exit_ip)")"
grep -q '^FAIL .*状态不为 online' <<<"$result"
result="$(FAKE_GUEST_EXIT=8.8.8.8 run_l2_host_direct "$(host_exit_ip)")"
grep -q '^FAIL .*出口不一致' <<<"$result"
export FAKE_NO_DIRECT=1
if host_exit_ip >/dev/null; then
  echo 'Issue #5: direct failure fell back to the proxy' >&2
  exit 1
fi
result="$(run_l2_host_direct '')"
grep -q '^BLOCKED .*不可比' <<<"$result"
grep -q '^PASS .*DHCP' <<<"$result"
grep -q '^PASS cch stop ' <<<"$result"
! grep -q '^FAIL' <<<"$result"
result="$(FAKE_GUEST_EXIT='' run_l2_host_direct '')"
grep -q '^BLOCKED .*不可比' <<<"$result"
! grep -q '^FAIL' <<<"$result"

# A guest without network passes only when the probe itself says so, and cch ends normally.
cut_off() { # cut_off EXPECTED curl|getent PROBE_STATUS [CCH_STATUS] [OUTPUT]
  local got
  got="$(
    guest_on() { printf '%b' "$output"; return "$status"; }
    status="${4:-0}" output="${5-noise\\r\\nprobe=$3\\r\\n}"
    guest_cut_off fixture "$2" closed open
  )"
  case "$got" in "$1"*) ;; *) echo "guest_cut_off $*: $got" >&2; exit 1 ;; esac
}
for status in 6 7 28; do cut_off 'PASS closed' curl "$status"; done
cut_off 'PASS closed' getent 2
for probe in curl getent; do
  cut_off 'FAIL open' "$probe" 0
  # Crashes, TLS errors and missing tools prove nothing.
  for status in 1 35 126 127 137 '' '6 7'; do cut_off 'FAIL closed' "$probe" "$status"; done
  cut_off 'FAIL closed' "$probe" 0 0 ''
done
for status in 1 124 137; do cut_off 'FAIL closed' curl 7 "$status"; done
# The command that reaches the guest must run there and report its own status.
mkdir "$work_area/guest"
printf '#!/bin/sh\nprintf "$FAKE_PEER"\nexit "$FAKE_STATUS"\n' >"$work_area/guest/curl"
cp "$work_area/guest/curl" "$work_area/guest/getent"; chmod +x "$work_area/guest/"*
while read -r probe status peer expected; do
  got="$(guest_on() { shift; FAKE_STATUS="$status" FAKE_PEER="${peer#-}" PATH="$work_area/guest:/bin:/usr/bin" "$@"; }
    guest_cut_off fixture "$probe" closed open)"
  [[ "$got" == "$expected"* ]] || { echo "guest_cut_off $probe $status $peer: $got" >&2; exit 1; }
done <<'EOF'
getent 2 - PASS closed
curl 6 - PASS closed
curl 7 192.0.2.1 PASS closed
curl 28 - PASS closed
curl 28 192.0.2.1 FAIL closed
curl 0 192.0.2.1 FAIL open
EOF

if [ "${CCH_HOSTILE:-0}" = 1 ]; then
  # Invoke the developer image's output guard directly. It must not write to this volume.
  if ( . "$ROOT/guest-image/scripts/data-root-guard.sh"; guard_out_dir /System/Volumes/Data ) \
       >"$work_area/system.out" 2>&1 ||
     ! grep -q 'refusing --out /System/Volumes/Data' "$work_area/system.out"; then
    echo 'hostile: system Data volume was not refused by the output guard' >&2
    exit 1
  fi
  # Test the production EXIT cleanup through a non-booting gate invocation under the hostile path.
  rc=0
  CCH_GATE_NODES='' CCH_GATE_REPORT_DIR="$work_area/报告 目录" \
    bash "$ROOT/scripts/m1-gate.sh" fixture-only >"$work_area/invalid.out" 2>&1 || rc=$?
  [ "$rc" = 2 ]
  compgen -G "$work_area/报告 目录/m1-gate-*.md" >/dev/null
fi
printf 'm1-gate-hostile: direct comparison PASS, no direct baseline BLOCKED, hostile=%s\n' "${CCH_HOSTILE:-0}"
