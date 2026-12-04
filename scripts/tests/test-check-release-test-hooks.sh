#!/usr/bin/env bash
# scripts/check-release-test-hooks.sh passes only when the symbol table was really read and has no cchouse
# *ForTesting symbol. `nm` / `swift demangle` are stubbed on PATH, so this runs without the Rust library or a build.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$ROOT/scripts/check-release-test-hooks.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
bin="$work/cchouse"
printf '#!/bin/sh\nexit 0\n' > "$bin"
chmod +x "$bin"

# Stub nm: prints $NM_OUT and exits with $NM_RC. Stub swift: `swift demangle` copies stdin unless $DEMANGLE_RC != 0.
cat > "$work/bin/nm" <<'SH'
#!/bin/sh
[ -n "${NM_OUT:-}" ] && printf '%s\n' "$NM_OUT"
[ "${NM_RC:-0}" = 0 ] || echo "nm: error: not a valid object file" >&2
exit "${NM_RC:-0}"
SH
cat > "$work/bin/swift" <<'SH'
#!/bin/sh
[ "$1" = demangle ] || exit 99
[ "${DEMANGLE_RC:-0}" = 0 ] || { echo "demangle broke" >&2; exit "$DEMANGLE_RC"; }
cat
SH
chmod +x "$work/bin/nm" "$work/bin/swift"

clean='0000 (__TEXT,__text) non-external CCHouseKit.BaseSetup.isWorking.getter : Swift.Bool'
hook='0001 (__DATA,__common) non-external direct field offset for CCHouseKit.BaseSetup.allowsLoopbackHTTPForTesting : Swift.Bool'
third='0002 (__TEXT,__constg_swiftt) non-external method descriptor for SwiftTerm.Terminal.resetParserForTesting() -> ()'

failures=0
expect() { # expect <0|1> <label> [env assignments...]
  local want="$1" label="$2"; shift 2
  local got=0
  env PATH="$work/bin:$PATH" "$@" bash "$CHECK" "$bin" > "$work/out" 2>&1 || got=$?
  [ "$got" -ne 0 ] && got=1
  if [ "$got" = "$want" ]; then
    echo "ok   $label"
  else
    echo "FAIL $label: want exit $want, got $got"; sed 's/^/     /' "$work/out"; failures=$((failures + 1))
  fi
}

expect 0 "clean cchouse symbol table passes"           NM_OUT="$clean"$'\n'"$third"
expect 1 "cchouse *ForTesting symbol fails"            NM_OUT="$clean"$'\n'"$hook"
expect 1 "nm cannot read the file (invalid object)"    NM_OUT="" NM_RC=1
expect 1 "nm errors after partial output"              NM_OUT="$clean" NM_RC=1
expect 1 "nm reads an empty symbol table"              NM_OUT=""
expect 1 "swift demangle fails"                        NM_OUT="$clean" DEMANGLE_RC=1
expect 1 "symbol table is not the cchouse executable"  NM_OUT="$third"

# Real `nm` against a non-Mach-O executable must fail (no PATH stubs).
real_got=0
bash "$CHECK" "$bin" > "$work/out" 2>&1 || real_got=$?
if [ "$real_got" -ne 0 ]; then
  echo "ok   real nm rejects non-Mach-O executable"
else
  echo "FAIL real nm rejects non-Mach-O executable: want non-zero, got 0"
  sed 's/^/     /' "$work/out"
  failures=$((failures + 1))
fi

# Verify real Swift symbols survive the same debug-only stripping used by build-app.sh.
cat >"$work/main.swift" <<'SWIFT'
final class BaseSetup {
    func start() { print("fixture") }
#if WITH_TEST_HOOK
    func installForTesting() { print("fixture hook") }
#endif
}
let setup = BaseSetup()
setup.start()
#if WITH_TEST_HOOK
setup.installForTesting()
#endif
SWIFT
swiftc -module-name CCHouseKit "$work/main.swift" -o "$work/clean"
swiftc -module-name CCHouseKit -D WITH_TEST_HOOK "$work/main.swift" -o "$work/hooked"
for executable in "$work/clean" "$work/hooked"; do
  codesign --remove-signature "$executable"
  /usr/bin/strip -S "$executable"
done
bash "$CHECK" "$work/clean"
if bash "$CHECK" "$work/hooked" >"$work/out" 2>&1 || ! grep -q 'contains test-only symbols' "$work/out"; then
  echo 'FAIL real Swift test hook survived stripped-binary verification' >&2
  failures=$((failures + 1))
fi

rm -f "$bin"
expect 1 "missing binary"                              NM_OUT="$clean"

[ "$failures" = 0 ] || { echo "test-check-release-test-hooks: $failures failure(s)"; exit 1; }
echo "test-check-release-test-hooks: OK"
