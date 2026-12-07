#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/scripts/run-shell-tests.py"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

if python3 -I "$RUNNER" >/dev/null 2>&1; then
  echo "FAIL: expected non-zero for empty argv" >&2
  exit 1
fi

if python3 -I "$RUNNER" "$work/does-not-exist.sh" >/dev/null 2>&1; then
  echo "FAIL: expected non-zero for missing script" >&2
  exit 1
fi

# Verify M1-gate scripts never run concurrently while unrelated scripts do run in parallel.
mkdir "$work/scripts"
cat >"$work/scripts/test-m1-gate-a.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.35
echo "m1-a-ok"
SH
cat >"$work/scripts/test-m1-gate-b.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.35
echo "m1-b-ok"
SH
cat >"$work/scripts/test-release-base-cache-fixture.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
# References cch-m1-gate cleanup scope by content
mkdir "$work/m1-lock"
trap 'rmdir "$work/m1-lock"' EXIT
sleep 0.25
echo "m1-content-ok"
SH
cat >"$work/scripts/test-fast-one.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
touch "$work/p1"
for _ in \$(seq 1 50); do
  [ -e "$work/p2" ] && { echo "parallel-1-ok"; exit 0; }
  sleep 0.05
done
echo "FAIL: independent scripts did not run concurrently" >&2
exit 1
SH
cat >"$work/scripts/test-fast-two.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
touch "$work/p2"
for _ in \$(seq 1 50); do
  [ -e "$work/p1" ] && { echo "parallel-2-ok"; exit 0; }
  sleep 0.05
done
echo "FAIL: independent scripts did not run concurrently" >&2
exit 1
SH

out="$(CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh)"
grep -q "Summary: 5/5 passed" <<<"$out"
grep -q "m1-a-ok" <<<"$out"
grep -q "m1-b-ok" <<<"$out"
grep -q "m1-content-ok" <<<"$out"
grep -q "parallel-1-ok" <<<"$out"
grep -q "parallel-2-ok" <<<"$out"

# Verify exit-code propagation when either an M1-lane script or standalone script fails.
cat >"$work/scripts/test-m1-gate-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "m1-intentional-failure"
exit 7
SH
if CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh >"$work/fail.out" 2>&1; then
  echo "FAIL: expected runner failure when M1 script failed" >&2
  exit 1
fi
grep -q "Summary: 5/6 passed" "$work/fail.out"
grep -q "FAILED: $work/scripts/test-m1-gate-fail.sh (exit 7" "$work/fail.out"
rm -f "$work/scripts/test-m1-gate-fail.sh"

cat >"$work/scripts/test-standalone-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "standalone-intentional-failure"
exit 3
SH
if CCH_SHELL_TEST_JOBS=4 python3 -I "$RUNNER" "$work"/scripts/test-*.sh >"$work/fail2.out" 2>&1; then
  echo "FAIL: expected runner failure when standalone script failed" >&2
  exit 1
fi
grep -q "Summary: 5/6 passed" "$work/fail2.out"
grep -q "FAILED: $work/scripts/test-standalone-fail.sh (exit 3" "$work/fail2.out"

echo "PASS: run-shell-tests parallel execution, M1 serialization, and exit propagation"
