#!/usr/bin/env bash
# cchouse's own test-only switches (anything named *ForTesting in CCHouseKit / CCHCore / cchouse) must not ship: build the release `cchouse` executable and
# fail when its symbol table still names one. Pass an already built binary as $1 to skip the build.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
bin="${1:-}"
if [ -z "$bin" ]; then
  swift build --package-path "$ROOT/app" --configuration release --product cchouse \
    --force-resolved-versions --disable-index-store -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings >&2
  bin="$(swift build --package-path "$ROOT/app" --configuration release --show-bin-path)/cchouse"
fi
[ -x "$bin" ] || { echo "check-release-test-hooks: missing $bin" >&2; exit 1; }
hits="$(nm -m "$bin" | swift demangle | grep -E '(CCHouseKit|CCHCore|cchouse)\.[^ ]*ForTesting' || true)"
if [ -n "$hits" ]; then
  echo "check-release-test-hooks: FAIL, release binary contains test-only symbols:" >&2
  echo "$hits" >&2
  exit 1
fi
echo "check-release-test-hooks: OK ($bin has no cchouse *ForTesting symbols)"
