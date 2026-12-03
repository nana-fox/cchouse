#!/usr/bin/env bash
# cchouse's own test-only switches (anything named *ForTesting in CCHouseKit / CCHCore / cchouse) must not ship:
# build the release `cchouse` executable and fail when its symbol table still names one. Pass an already built
# binary as $1 to skip the build. Passes only when the symbol table was read and demangled successfully, is not
# empty, and has no hit; any tool error fails the check.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "check-release-test-hooks: FAIL, $*" >&2; exit 1; }
bin="${1:-}"
if [ -z "$bin" ]; then
  swift build --package-path "$ROOT/app" --configuration release --product cchouse \
    --force-resolved-versions --disable-index-store -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings >&2
  bin="$(swift build --package-path "$ROOT/app" --configuration release --show-bin-path)/cchouse"
fi
[ -f "$bin" ] && [ -x "$bin" ] || die "missing executable $bin"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
nm -m "$bin" > "$work/symbols" 2> "$work/nm.err" || die "nm could not read $bin: $(head -3 "$work/nm.err")"
[ -s "$work/symbols" ] || die "nm read no symbols from $bin"
swift demangle < "$work/symbols" > "$work/demangled" 2> "$work/demangle.err" \
  || die "swift demangle failed: $(head -3 "$work/demangle.err")"
[ -s "$work/demangled" ] || die "swift demangle produced nothing for $bin"
# A real cchouse binary always names this type; its absence means the table is not what we think it is.
grep -q 'CCHouseKit\.BaseSetup' "$work/demangled" || die "$bin does not look like the cchouse executable"
rc=0
hits="$(grep -E '(CCHouseKit|CCHCore|cchouse)\.[^ ]*ForTesting' "$work/demangled")" || rc=$?
case "$rc" in
  0) die "release binary contains test-only symbols:
$hits" ;;
  1) ;;
  *) die "grep failed ($rc)" ;;
esac
echo "check-release-test-hooks: OK ($bin has no cchouse *ForTesting symbols)"
