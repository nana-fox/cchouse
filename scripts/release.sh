#!/usr/bin/env bash
# Single non-skippable release pipeline for cchouse:
#   scripts/release.sh v0.1.6 [--out DIR]
#
# Enforces:
# 1. Clean git worktree and Info.plist CFBundleShortVersionString == VERSION
# 2. Builds and tests the locked Rust workspace in release mode with strict warnings and path remapping
# 3. Runs Swift tests (-warnings-as-errors), guest-image, DMG, and release tests, and the privacy audit
# 4. Deletes any stale app/build/cchouse.app before building and checking the version of a fresh app
# 5. Signs, notarizes, and builds DMG via scripts/build-dmg.sh
# 6. Mounts the produced DMG read-only and verifies the bundled app's Info.plist version & codesign
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release: $*" >&2; exit 1; }
usage() { echo 'usage: release.sh VERSION [--out DIR]'; }

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="$1"; shift
[[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die "invalid version: $version"
tag="v${version#v}"
short_ver="${version#v}"
out="$ROOT/dist/$tag"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out) [ "$#" -ge 2 ] && [ -n "$2" ] || die '--out requires a path'; out="$2"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done

cd "$ROOT"
[ -z "$(git status --porcelain)" ] || die 'git worktree is dirty; commit all changes before releasing'
plist_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/Resources/Info.plist")"
[ "$plist_ver" = "$short_ver" ] || die "app/Resources/Info.plist has '$plist_ver', expected '$short_ver'"

echo "== 1/4: tests & privacy audit"
unset CARGO_ENCODED_RUSTFLAGS
export MACOSX_DEPLOYMENT_TARGET=14.0 CARGO_PROFILE_RELEASE_STRIP=none CARGO_TERM_COLOR=never
export RUSTFLAGS="-D warnings --remap-path-prefix=$HOME=/home --remap-path-prefix=$ROOT=/src"
export CCH_NETHELPER="$ROOT/rust/target/release/cch-nethelper"
cargo build --manifest-path "$ROOT/rust/Cargo.toml" --workspace --locked --release
cargo test --manifest-path "$ROOT/rust/Cargo.toml" --workspace --locked --release -- --test-threads=1
swift test --package-path app -Xswiftc -warnings-as-errors
bash guest-image/tests/test-first-use-claude.sh
bash scripts/tests/test-build-dmg.sh
bash scripts/tests/test-release.sh
bash scripts/privacy-audit.sh

echo "== 2/4: clean & fresh app build ($short_ver)"
rm -rf "$ROOT/app/build/cchouse.app"
bash "$ROOT/app/scripts/build-app.sh"
built_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/build/cchouse.app/Contents/Info.plist")"
[ "$built_ver" = "$short_ver" ] || die "freshly built app has '$built_ver', expected '$short_ver'"

echo "== 3/4: sign, notarize & package DMG"
mkdir -p "$out"
bash "$ROOT/scripts/build-dmg.sh" "$tag" --out "$out"

echo "== 4/4: mount DMG & verify bundled app version"
dmg="$out/cchouse-$tag-arm64.dmg"
mnt="$(mktemp -d "${TMPDIR:-/tmp}/cch-release-verify.XXXXXX")"
cleanup() {
  hdiutil detach "$mnt" -quiet 2>/dev/null || true
  rmdir "$mnt" 2>/dev/null || true
}
trap cleanup EXIT
hdiutil attach "$dmg" -readonly -nobrowse -mountpoint "$mnt" -quiet
dmg_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$mnt/cchouse.app/Contents/Info.plist")"
[ "$dmg_ver" = "$short_ver" ] || die "DMG contains stale app version '$dmg_ver', expected '$short_ver'"
codesign --verify --deep --strict "$mnt/cchouse.app"
echo "verified DMG $dmg: cchouse.app $dmg_ver ($(shasum -a 256 "$dmg" | cut -d' ' -f1))"
