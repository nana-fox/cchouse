#!/usr/bin/env bash
# scripts/dev-run.sh refuses the release data root (directly, case-folded, via a symlink, a child or a parent) and
# seeds a new dev data root with clones of base/ (only for the bundled disk_id) and claude-bin/, never accounts/,
# secrets/ or state.json. Runs against a throwaway HOME with --no-build --no-launch: no toolchain, no App.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUN="$ROOT/scripts/dev-run.sh"
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || { echo "skip dev-run (Apple Silicon only)"; exit 0; }
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
# A non-ASCII (NFC) component, so its NFD spelling names the same directory with different bytes.
fake="$work/$(python3 -I -c 'print("h\u00f6me")')"
nfd() { python3 -I -c 'import sys, unicodedata; print(unicodedata.normalize("NFD", sys.argv[1]))' "$1"; }
official="$fake/Library/Application Support/cchouse"
dev="$fake/Library/Application Support/cchouse-dev"
disk_id="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["disk_id"])' "$ROOT/app/Resources/runtime-manifest.json")"

failures=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; failures=$((failures + 1)); }
run() { HOME="$fake" bash "$RUN" --no-build --no-launch "$@"; }

make_official() { # make_official <disk_id>
  rm -rf "$official" "$dev"
  mkdir -p "$official/base" "$official/claude-bin/versions/2.1.0" "$official/accounts/a" "$official/secrets"
  printf '3\n' > "$official/layout-version"
  printf 'disk' > "$official/base/debian13-arm64.raw"
  printf 'efi' > "$official/base/debian13-arm64.efi"
  printf '{"disk_id": "%s"}' "$1" > "$official/base/manifest.json"
  printf '2.1.0\n' > "$official/claude-bin/current"
  printf 'bin' > "$official/claude-bin/versions/2.1.0/claude"
  : > "$official/claude-bin/.install.lock"
  printf 'secret' > "$official/secrets/a.json"
  printf '{}' > "$official/state.json"
}

make_official "$disk_id"
mkdir -p "$work/links"
ln -s "$official" "$work/links/to-official"
for home in "$official" "$official/" "$fake/Library/Application Support/CCHOUSE" "$official/accounts/x" \
            "$work/links/to-official" "$work/links/to-official/sub" "$fake/Library/Application Support" "$fake"; do
  if run --home "$home" > "$work/out" 2>&1; then
    bad "accepted $home"
  elif grep -q 'refusing' "$work/out"; then
    ok "refuses ${home#"$work"/}"
  else
    bad "wrong error for $home: $(cat "$work/out")"
  fi
done
[ ! -e "$dev" ] && ok 'a refusal creates nothing' || bad 'a refusal created the dev root'

snapshot() { (cd "$official" && find . -print0 | sort -z | xargs -0 stat -f '%N %i %m %p %z') ; }
before="$(snapshot)"
run > "$work/out" 2>&1 || bad "seed failed: $(cat "$work/out")"
[ "$(snapshot)" = "$before" ] && ok 'the release root is unchanged' || bad 'the release root changed'
[ "$(cat "$dev/layout-version")" = 3 ] && ok 'layout-version 3' || bad 'layout-version'
[ "$(stat -f %Lp "$dev")" = 700 ] && ok 'dev root is 0700' || bad "dev root mode $(stat -f %Lp "$dev")"
for f in base/debian13-arm64.raw base/debian13-arm64.efi base/manifest.json claude-bin/current claude-bin/versions/2.1.0/claude; do
  if cmp -s "$official/$f" "$dev/$f" && [ "$(stat -f %l "$dev/$f")" = 1 ] &&
     [ "$(stat -f %i "$official/$f")" != "$(stat -f %i "$dev/$f")" ]; then
    ok "cloned $f"
  else
    bad "not an independent copy: $f"
  fi
done
for f in accounts secrets state.json claude-bin/.install.lock base/.archive-sha256; do
  [ ! -e "$dev/$f" ] && ok "did not copy $f" || bad "copied $f"
done
[ -z "$(find "$(dirname "$dev")" -maxdepth 1 -name '.cchouse-dev-seed.*')" ] && ok 'no staging left' || bad 'staging left behind'

printf 'mine' > "$dev/base/debian13-arm64.raw"
run > "$work/out" 2>&1 || bad "second run failed: $(cat "$work/out")"
[ "$(cat "$dev/base/debian13-arm64.raw")" = mine ] && ok 'an existing dev root is left alone' || bad 'reseeded an existing root'

make_official "$(printf '0%.0s' {1..64})"
run > "$work/out" 2>&1 || bad "mismatch run failed: $(cat "$work/out")"
if [ ! -e "$dev/base" ] && [ -f "$dev/claude-bin/current" ] && grep -q 'does not match' "$work/out"; then
  ok 'a base for another disk_id is not cloned'
else
  bad 'mismatched base handling'
fi

make_official "$disk_id"
mkdir -p "$dev"
: > "$dev/.DS_Store"
run > "$work/out" 2>&1 || bad "empty-root run failed: $(cat "$work/out")"
[ -f "$dev/base/manifest.json" ] && ok 'an empty dev root (Finder litter only) is seeded' || bad 'empty dev root not seeded'

rm -rf "$official" "$dev"
run > "$work/out" 2>&1 || bad "no-release run failed: $(cat "$work/out")"
[ ! -e "$dev" ] && ok 'nothing to seed creates nothing' || bad 'created a root with nothing to seed'

# Aliases of the same directory: the Data-volume firmlink path, NFD spelling, case, with and without a
# not-yet-created suffix, and with the release root missing (only its parent exists).
refuses() { # refuses <label> <home>
  if run --home "$2" > "$work/out" 2>&1; then
    bad "accepted $1"
  elif grep -q 'refusing' "$work/out"; then
    ok "refuses $1"
  else
    bad "wrong error for $1: $(cat "$work/out")"
  fi
}
make_official "$disk_id"
real_official="$(python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$official")"
if [ -d "/System/Volumes/Data$real_official" ]; then
  refuses 'the Data-volume path' "/System/Volumes/Data$real_official"
  refuses 'a new child under the Data-volume path' "/System/Volumes/Data$real_official/new/child"
  refuses 'a Data-volume parent' "/System/Volumes/Data$(dirname "$real_official")"
else
  echo "skip Data-volume aliases (no /System/Volumes/Data$real_official)"
fi
refuses 'an NFD spelling' "$(nfd "$official")"
refuses 'a new child under an NFD spelling' "$(nfd "$official")/new"
refuses 'an NFD, upper-case spelling' "$(nfd "$fake")/Library/Application Support/CCHouse"
rm -rf "$official"
refuses 'a missing release root in NFD' "$(nfd "$official")"
refuses 'a missing release root, case-folded' "$fake/library/application support/CCHOUSE/x"
[ ! -e "$official" ] && ok 'refusals create no release root' || bad 'a refusal created the release root'

# Seeding never follows or copies a symlink (or a hard-linked file) out of the release root.
leaked() { grep -rqs 'secret' "$dev" || [ -n "$(find "$dev" -type l 2>/dev/null)" ]; }
seed_case() { # seed_case <label> <part that must stay unseeded: base|claude-bin> <setup...>
  local label="$1" part="$2"; shift 2
  make_official "$disk_id"
  "$@"
  run > "$work/out" 2>&1 || { bad "$label: run failed: $(cat "$work/out")"; return; }
  if leaked; then
    bad "$label: secret or symlink copied"
  elif [ -e "$dev/$part" ]; then
    bad "$label: seeded $part"
  else
    ok "$label"
  fi
}
seed_case 'a symlinked disk image is not cloned' base \
  ln -sf "$official/secrets/a.json" "$official/base/debian13-arm64.raw"
seed_case 'a symlinked manifest is not read' base \
  ln -sf "$official/secrets/a.json" "$official/base/manifest.json"
seed_case 'a symlinked base/ is not cloned' base \
  sh -c 'rm -rf "$1/base" && mkdir "$1/decoy" && ln -s "$1/decoy" "$1/base"' _ "$official"
seed_case 'a hard-linked disk image is not cloned' base \
  ln -f "$official/secrets/a.json" "$official/base/debian13-arm64.raw"
seed_case 'a symlink inside claude-bin/ is not cloned' claude-bin \
  ln -sf "$official/secrets/a.json" "$official/claude-bin/versions/2.1.0/claude"
seed_case 'a symlinked claude-bin/current is not cloned' claude-bin \
  ln -sf "$official/secrets/a.json" "$official/claude-bin/current"
seed_case 'a symlinked claude-bin/versions is not cloned' claude-bin \
  sh -c 'rm -rf "$1/claude-bin/versions" && ln -s "$1/secrets" "$1/claude-bin/versions"' _ "$official"
seed_case 'a symlinked claude-bin/ is not cloned' claude-bin \
  sh -c 'mv "$1/claude-bin" "$1/cb" && ln -s "$1/cb" "$1/claude-bin"' _ "$official"

if HOME="$fake" bash "$RUN" --bogus > "$work/out" 2>&1; then bad 'accepted --bogus'; else ok 'rejects unknown options'; fi

[ "$failures" -eq 0 ] || { echo "dev-run: $failures failure(s)" >&2; exit 1; }
echo "PASS dev-run data-root guard and seeding"
