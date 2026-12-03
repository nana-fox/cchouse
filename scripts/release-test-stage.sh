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
swift test --package-path app -Xswiftc -warnings-as-errors
bash guest-image/tests/test-first-use-claude.sh
bash scripts/tests/test-build-dmg.sh
bash scripts/tests/test-release.sh
bash scripts/privacy-audit.sh
