#!/usr/bin/env bash
# guest-image/tests/test-data-root-guard.sh — build.sh must never write into old cchouse-cli data.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/scripts/data-root-guard.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; failn=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*" >&2; failn=$((failn + 1)); }
refused() { ( guard_data_root "$1" ) >/dev/null 2>&1 && return 1 || return 0; }

guard_data_root "$T/new" && [ "$(cat "$T/new/layout-version")" = 3 ] && ok || bad "new root gets marker"
[ "$(stat -f %Lp "$T/new/layout-version")" = 600 ] && ok || bad "marker mode"
mkdir -p "$T/new/base"; guard_data_root "$T/new" && ok || bad "marked root accepted"
mkdir -p "$T/empty"; touch "$T/empty/.DS_Store"; guard_data_root "$T/empty" && [ -f "$T/empty/layout-version" ] && ok || bad "empty root"
mkdir -p "$T/cli/cc01"; echo secret > "$T/cli/cc01/instance.env"
refused "$T/cli" && [ ! -e "$T/cli/layout-version" ] && ok || bad "instance.env refused untouched"
mkdir -p "$T/front"; echo x > "$T/front/front.env"; refused "$T/front" && ok || bad "front.env refused"
mkdir -p "$T/unmarked/run"; refused "$T/unmarked" && [ ! -e "$T/unmarked/layout-version" ] && ok || bad "unmarked refused"
for version in 1 2 '' 4; do
  dir="$T/version-$version"
  mkdir -p "$dir"
  printf '%s\n' "$version" >"$dir/layout-version"
  cp "$dir/layout-version" "$T/expected"
  refused "$dir" && cmp -s "$dir/layout-version" "$T/expected" && ok || bad "unsupported layout rejected untouched"
done

# build.sh --out must not bypass the guard (Codex P1-4).
oref() { ( guard_out_dir "$1" ) >/dev/null 2>&1 && return 1 || return 0; }
oref "$T/cli" && ok || bad "--out = cchouse-cli root refused"
oref "$T/cli/cc01" && ok || bad "--out = cchouse-cli instance dir refused"
oref "$T/cli/base" && [ ! -e "$T/cli/base" ] && ok || bad "--out under cchouse-cli root refused, nothing created"
oref "$T/front/base" && ok || bad "--out under front.env root refused"
mkdir -p "$T/x/cchouse-cli/y"; oref "$T/x/cchouse-cli/y/base" && ok || bad "cchouse-cli path component refused"
mkdir -p "$T/x/cchouse-cli-backup-1"; oref "$T/x/cchouse-cli-backup-1" && ok || bad "cchouse-cli backup dir refused"
oref "$T/version-4/base" && ok || bad "--out under unknown-version root refused"
oref "$T/version-2/base" && ok || bad "--out under layout 2 refused"
mkdir -p "$T/busy"; echo keep > "$T/busy/notes.txt"; oref "$T/busy" && [ "$(cat "$T/busy/notes.txt")" = keep ] && ok || bad "non-empty foreign --out refused"
(cd "$T" && oref "cli/base") && ok || bad "relative --out refused"
ln -s "$T/cli" "$T/link"; oref "$T/link/base" && ok || bad "--out via symlink into cchouse-cli refused"
oref "" && ok || bad "empty --out refused"
touch "$T/afile"; oref "$T/afile" && ok || bad "file --out refused"
# --out inside an explicit CCHOUSE_HOME that is non-empty and unmarked (Codex gate A re-review).
mkdir -p "$T/home-unmarked/accounts"
( CCHOUSE_HOME="$T/home-unmarked"; oref "$T/home-unmarked/base" ) && [ ! -e "$T/home-unmarked/base" ] && [ ! -e "$T/home-unmarked/layout-version" ] && ok || bad "--out under unmarked explicit CCHOUSE_HOME refused"
( CCHOUSE_HOME="$T/home-unmarked"; oref "$T/home-unmarked" ) && ok || bad "--out = unmarked explicit CCHOUSE_HOME refused"
( cd "$T" && CCHOUSE_HOME="home-unmarked"; oref "$T/home-unmarked/base" ) && ok || bad "relative CCHOUSE_HOME resolved"
( CCHOUSE_HOME="$T/new"; guard_out_dir "$T/new/base" ) && ok || bad "--out under marked explicit CCHOUSE_HOME accepted"
( CCHOUSE_HOME="$T/fresh-home"; guard_out_dir "$T/fresh-home/base" ) && [ ! -e "$T/fresh-home" ] && ok || bad "--out under missing CCHOUSE_HOME accepted, nothing written"
if [ "$(uname -m)" = arm64 ]; then
  CCHOUSE_HOME="$T/home-unmarked" "$HERE/build.sh" --out "$T/home-unmarked/base" >/dev/null 2>"$T/b2.err" && bad "build.sh --out into unmarked CCHOUSE_HOME ran" || { grep -q "not a usable cchouse root" "$T/b2.err" && ok || bad "build.sh unmarked-home message"; }
fi
# Accepted: fresh dir, previous export, base/ of a marked root.
( guard_out_dir "$T/fresh/out" ) && [ ! -e "$T/fresh" ] && ok || bad "fresh --out accepted without writes"
mkdir -p "$T/prev/.staging"; touch "$T/prev/debian13-arm64.raw" "$T/prev/manifest.json"
( guard_out_dir "$T/prev" ) && ok || bad "previous export accepted"
( guard_out_dir "$T/new/base" ) && ok || bad "base/ of a marked root accepted"
# build.sh itself refuses before building anything.
if [ "$(uname -m)" = arm64 ]; then
  if "$HERE/build.sh" --out "$T/cli/base" >/dev/null 2>"$T/b.err"; then bad "build.sh --out cchouse-cli ran"
  else grep -q "refusing --out" "$T/b.err" && [ ! -e "$T/cli/base" ] && ok || bad "build.sh --out refusal message"; fi
  "$HERE/build.sh" --out >/dev/null 2>&1 && bad "build.sh --out without dir ran" || ok
fi
echo "data-root-guard: $pass passed, $failn failed"
[ "$failn" = 0 ]
