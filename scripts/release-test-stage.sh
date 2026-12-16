#!/usr/bin/env bash
# The formal release's test phase. The caller supplies one freshly built Rust artifact directory
# and an isolated CCHOUSE_HOME. This stage never packages, signs or publishes an app.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "$*" in
  --clean|--incremental) ;;
  *) echo 'usage: release-test-stage.sh --clean|--incremental' >&2; exit 2 ;;
esac
: "${CCH_GATEWAY_LIB_DIR:?set the fresh Rust artifact directory}"
: "${CCHOUSE_HOME:?set a private test data directory}"
export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
[ -x "$CCH_NETHELPER" ] || { echo 'release tests: missing fresh cch-nethelper' >&2; exit 1; }

cd "$ROOT"
unset CCH_GATE_NODES CCH_GATE_DMG CCH_GATE_BASE CCH_GATE_DL_CACHE
test_work="$(mktemp -d "${TMPDIR:-/tmp}/cch-release-tests.XXXXXX")"
trap 'rm -rf -- "$test_work"' EXIT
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
# Plugin archive fixtures require a 0644 manifest. Keep the build root private
# and scope the normal file creation mask to the App test process.
mkdir -p app/.build
(
  umask 022
  bash "$ROOT/scripts/with-case-sensitive-apfs.sh" \
    swift test --package-path app --force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings
)
swift test --package-path cli --force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings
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
PATH="$test_work:$PATH" CCH_HOSTILE=1 python3 -I scripts/run-shell-tests.py --lane all
bash scripts/privacy-audit.sh
