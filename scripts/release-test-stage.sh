#!/usr/bin/env bash
# The formal release's test phase. The caller supplies one freshly built Rust artifact directory
# and an isolated CCHOUSE_HOME. This stage never packages, signs or publishes an app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${CCH_GATEWAY_LIB_DIR:?set the fresh Rust artifact directory}"
: "${CCHOUSE_HOME:?set a private test data directory}"
export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
[ -x "$CCH_NETHELPER" ] || { echo 'release tests: missing fresh cch-nethelper' >&2; exit 1; }

cd "$ROOT"
swift package --package-path app clean
swift package --package-path cli clean
unset CCH_OFFICIAL_BASE_ARCHIVE CCH_OFFICIAL_BASE_SHA256 CCH_GATE_NODES CCH_GATE_DMG CCH_GATE_BASE
bash "$ROOT/scripts/with-case-sensitive-apfs.sh" \
  swift test --package-path app --force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings
swift test --package-path cli --force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings
# The disk soak boots real VMs and is run separately from the hermetic tests.
for test in guest-image/tests/test-*.sh scripts/tests/test-*.sh; do
  CCH_HOSTILE=1 bash "$test"
done
bash scripts/privacy-audit.sh
