#!/usr/bin/env bash
# The formal release's test phase. The caller supplies one freshly built Rust artifact directory
# and an isolated CCHOUSE_HOME. This stage never packages, signs or publishes an app.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
skip_script_tests=no
case "$*" in
  --clean|--incremental) ;;
  "--clean --skip-release-script-tests"|"--incremental --skip-release-script-tests") skip_script_tests=yes ;;
  *) echo 'usage: release-test-stage.sh --clean|--incremental [--skip-release-script-tests]' >&2; exit 2 ;;
esac
: "${CCH_GATEWAY_LIB_DIR:?set the fresh Rust artifact directory}"
: "${CCHOUSE_HOME:?set a private test data directory}"
export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
[ -x "$CCH_NETHELPER" ] || { echo 'release tests: missing fresh cch-nethelper' >&2; exit 1; }

cd "$ROOT"
unset CCH_GATE_NODES CCH_GATE_DMG CCH_GATE_BASE CCH_GATE_DL_CACHE
# Under /tmp, so the script tests' TMPDIR inside it keeps Unix socket paths within sockaddr_un's limit.
test_work="$(mktemp -d /tmp/cch-release-tests.XXXXXX)"
swift_pid="" shell_pid="" shell_log="$test_work/shell-tests.log"
# Each side owns a process group. The shell runner reaps its per-test sessions on SIGTERM,
# and the APFS wrapper detaches its volume, so give both time before SIGKILL.
stop_sides() {
  local p deadline=$((SECONDS + 30))
  for p in $swift_pid $shell_pid; do kill -TERM -- "-$p" 2>/dev/null || true; done
  for p in $swift_pid $shell_pid; do
    while kill -0 -- "-$p" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
    kill -KILL -- "-$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  swift_pid="" shell_pid=""
}
finish() {
  local status=$?
  # Nobody may be reading the log any more; the removal and the original status must survive that.
  trap '' INT TERM HUP PIPE
  stop_sides
  if [ -s "$shell_log" ]; then cat "$shell_log" || true; fi
  rm -rf -- "$test_work" || true
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
# Cargo's release tests can build binaries too. Keep them separate from the helper being packaged.
(
  export CARGO_TARGET_DIR="$test_work/cargo"
  mkdir "$CARGO_TARGET_DIR"
  cargo clippy --manifest-path rust/Cargo.toml --workspace --exclude cch-guestd --locked --all-targets -- -D warnings
  cargo test --manifest-path rust/Cargo.toml --workspace --exclude cch-guestd --locked --release
)
if [ "$1" = --clean ]; then
  swift package --package-path app clean
  swift package --package-path cli clean
fi
# Tests using python3 -I ignore PYTHONDONTWRITEBYTECODE. Avoid dirtying the release checkout.
python="$(command -v python3)"
printf '#!/bin/bash\nexec %q -B "$@"\n' "$python" >"$test_work/python3"
chmod 700 "$test_work/python3"
# The disk soak boots real VMs and is run separately from the hermetic tests.
for test_dir in guest-image/tests scripts/tests; do
  found=0
  for test in "$test_dir"/test-*.sh; do
    if [ -f "$test" ]; then
      found=1
      break
    fi
  done
  if [ "$found" -eq 0 ]; then
    echo "release tests: no shell tests found in $test_dir" >&2
    exit 1
  fi
done
shell_args=(--lane all --fail-fast)
if [ "$skip_script_tests" = yes ]; then
  shell_args+=(--exclude scripts/tests/test-install-sh.sh --exclude scripts/tests/test-release.sh)
fi
swift_options=(--force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings)
# Plugin archive fixtures require a 0644 manifest. Keep the build root private
# and scope the normal file creation mask to the App build and test processes.
mkdir -p app/.build
# Compile first, like ci-native.sh: the compiler would starve script tests that have time limits.
(umask 022; swift build --build-tests --package-path app "${swift_options[@]}")
swift build --build-tests --package-path cli "${swift_options[@]}"
mkdir "$test_work/t"
set -m
# Script tests yield the CPU so the time-limited App and CLI tests keep their pace.
TMPDIR="$test_work/t" PATH="$test_work:$PATH" CCH_HOSTILE=1 nice -n 10 python3 -I scripts/run-shell-tests.py "${shell_args[@]}" \
  </dev/null >"$shell_log" 2>&1 &
shell_pid=$!
(
  (
    umask 022
    bash "$ROOT/scripts/with-case-sensitive-apfs.sh" swift test --package-path app --skip-build "${swift_options[@]}"
  )
  swift test --package-path cli --skip-build "${swift_options[@]}"
) </dev/null &
swift_pid=$!
set +m
# Fail fast: once either side fails, stop the other instead of waiting for it.
swift_rc="" shell_rc=""
while [ -z "$swift_rc" ] || [ -z "$shell_rc" ]; do
  if [ -z "$swift_rc" ] && ! kill -0 "$swift_pid" 2>/dev/null; then
    swift_rc=0; wait "$swift_pid" || swift_rc=$?; swift_pid=""
  fi
  if [ -z "$shell_rc" ] && ! kill -0 "$shell_pid" 2>/dev/null; then
    shell_rc=0; wait "$shell_pid" || shell_rc=$?; shell_pid=""
  fi
  if [ "${swift_rc:-0}" -ne 0 ] || [ "${shell_rc:-0}" -ne 0 ]; then
    echo "release tests: stopping after a failure (Swift ${swift_rc:-stopped}, shell ${shell_rc:-stopped})" >&2
    exit 1
  fi
  if [ -z "$swift_rc" ] || [ -z "$shell_rc" ]; then sleep 0.2; fi
done
cat "$shell_log"
rm -f -- "$shell_log"
bash scripts/privacy-audit.sh
