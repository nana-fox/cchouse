#!/usr/bin/env bash
# Exercise the audit script with a fake bundle and captures. No AppKit code runs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
[ "$(uname -s)" = Darwin ] || { echo "skip ux-live-audit (macOS only)"; exit 0; }
work="$(mktemp -d)"

cleanup() {
  local log pid
  for log in "$work"/case-*/launches; do
    [ -s "$log" ] || continue
    pid="$(tail -n 1 "$log" | cut -d ' ' -f 1)"
    case "$(ps -p "$pid" -o command=)" in
      "$bundle/MacOS/cchouse "*) kill -KILL "$pid" 2>/dev/null || true ;;
    esac
  done
  rm -rf -- "$work"
}
trap cleanup EXIT

fixture="$work/fixture"
bundle="$fixture/app/build/cchouse-dev.app/Contents"
mkdir -p "$fixture/scripts" "$fixture/app/Resources" "$bundle/MacOS" "$work/bin"
cp "$ROOT/scripts/ux-live-audit.sh" "$ROOT/scripts/dev-run-guard.py" "$fixture/scripts/"
cp "$ROOT/app/Resources/runtime-manifest.json" "$fixture/app/Resources/"
sha="$(git -C "$ROOT" rev-parse --verify HEAD)"
/usr/bin/plutil -create xml1 "$bundle/Info.plist"
/usr/bin/plutil -insert CCHGitCommit -string "$sha" "$bundle/Info.plist"

cat > "$work/bin/git" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ "$*" = "-C $AUDIT_FIXTURE rev-parse --verify HEAD" ]
printf '%s\n' "$AUDIT_SHA"
SH

cat > "$bundle/MacOS/cchouse" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s %s\n' "$$" "$CCH_BACKGROUND" "${CCH_PREVIEW_MENU-unset}" >> "$AUDIT_LAUNCHES"
if [ "$AUDIT_MODE" = fail-keep ] && [ -z "${CCH_PREVIEW_DESKTOP+x}" ]; then
  printf '%s exit\n' "$$" > "$AUDIT_READY"
  exit 23
fi
printf '%s ready\n' "$$" > "$AUDIT_READY"
exec -a "$0" /bin/sleep 120
SH

# Replace the audit's fixed launch delays with a handshake from the fake app.
cat > "$work/bin/sleep" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
for _ in {1..100}; do
  if [ -s "$AUDIT_READY" ]; then
    read -r pid state < "$AUDIT_READY"
    if [ "$state" = ready ] || ! kill -0 "$pid" 2>/dev/null; then
      rm "$AUDIT_READY"
      exit 0
    fi
  fi
  /bin/sleep 0.02
done
echo 'fake app did not finish starting' >&2
exit 1
SH

cat > "$work/bin/swift" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
cat >/dev/null
case "$#" in
  6)
    if [ "$AUDIT_MODE" = fail-capture ]; then exit 19; fi
    printf 'capture\n' > "$3" ;;
  3) printf 'crop\n' > "$3" ;;
  2)
    for name in desktop-tabs-{standard,standard-dark,installed,installed-dark}; do
      printf 'crop\n' > "$2/$name.png"
    done ;;
  *) exit 99 ;;
esac
SH
chmod +x "$bundle/MacOS/cchouse" "$work/bin/"*

failures=0
bad() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }

run_case() {
  local mode="$1"
  shift
  case_dir="$work/case-$mode"
  mkdir -p "$case_dir/tmp" "$case_dir/home" "$case_dir/shots"
  printf 'stale\n' > "$case_dir/shots/03-menu-open.png"
  printf 'stale\n' > "$case_dir/shots/15-workspace-view-menu.png"
  status=0
  env -i PATH="$work/bin:$PATH" HOME="$case_dir/home" TMPDIR="$case_dir/tmp" \
    AUDIT_MODE="$mode" AUDIT_FIXTURE="$fixture" AUDIT_SHA="$sha" AUDIT_LAUNCHES="$case_dir/launches" \
    AUDIT_READY="$case_dir/ready" CCH_PREVIEW_MENU=1 \
    bash "$fixture/scripts/ux-live-audit.sh" "$case_dir/shots" --no-build "$@" \
    > "$case_dir/out" 2>&1 || status=$?
  [ -s "$case_dir/launches" ] || { cat "$case_dir/out" >&2; exit 1; }
  last_pid="$(tail -n 1 "$case_dir/launches" | cut -d ' ' -f 1)"
}

check_cleaned() {
  if kill -0 "$last_pid" 2>/dev/null; then bad "$1 left its app running"; fi
  if [ -n "$(find "$case_dir/tmp" -mindepth 1 -maxdepth 1 -print)" ]; then
    bad "$1 left temporary directories"
  fi
}

run_case fail-capture --keep-open
[ "$status" -eq 19 ] || bad "capture failure should propagate exit 19 (got $status)"
[ "$(cut -d ' ' -f 2- "$case_dir/launches")" = '1 unset' ] || bad 'background capture inherited the menu request'
check_cleaned 'failed capture with --keep-open'

run_case default --keep-open
[ "$status" -eq 0 ] || bad "default run should succeed (got $status)"
[ "$(cut -d ' ' -f 2- "$case_dir/launches" | sort -u)" = '1 unset' ] || bad 'ordinary or kept-open launch inherited the menu request'
kill -0 "$last_pid" 2>/dev/null || bad 'successful --keep-open did not retain its app'
[ -n "$(find "$case_dir/tmp" -mindepth 1 -maxdepth 1 -name 'cchouse-ux-audit.*')" ] || bad 'successful --keep-open did not retain its data root'
if [ -n "$(find "$case_dir/tmp" -mindepth 1 -maxdepth 1 -name 'cchouse-ux-audit-stage.*')" ]; then
  bad 'successful --keep-open retained the staging directory'
fi
if grep -Eq '03-menu-open\.png|15-workspace-view-menu\.png' "$case_dir/out"; then
  bad 'default run listed stale menu shots'
fi
[ "$(grep -c '\.png$' "$case_dir/out")" = 17 ] || bad 'default run should list all 17 background shots'

run_case menus --with-menus
[ "$status" -eq 0 ] || bad "menu run should succeed (got $status)"
[ "$(cut -d ' ' -f 2- "$case_dir/launches" | sort | uniq -c | awk '{$1=$1; print}')" = $'1 0 1\n1 0 workspace\n12 1 unset' ] || bad 'menu requests should be confined to the two explicit menu launches'
[ "$(grep -c '\.png$' "$case_dir/out")" = 19 ] || bad 'menu run should list all 19 shots'
check_cleaned 'menu run'

run_case fail-keep --keep-open
[ "$status" -eq 1 ] || bad "failed kept-open launch should return exit 1 (got $status)"
if grep -q 'kept open PID' "$case_dir/out"; then bad 'failed kept-open launch reported success'; fi
check_cleaned 'failed final launch with --keep-open'

[ "$failures" -eq 0 ] || exit 1
echo 'PASS: audit launch environment, kept-open cleanup and current-run outputs'
