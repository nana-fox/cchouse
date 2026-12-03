#!/usr/bin/env bash
# Single non-skippable release pipeline for cchouse:
#   scripts/release.sh v0.1.6 [--out DIR]
#
# Requires a clean git worktree and Info.plist CFBundleShortVersionString == VERSION.
# 1. Runs full Swift tests (-warnings-as-errors), guest-image tests, build-dmg tests, and privacy audit
# 2. Builds Rust from scratch and cleans the Swift build products before compiling
# 3. Signs, notarizes, and builds DMG via scripts/build-dmg.sh
# 4. Runs signature, notarization and base smoke gates before publishing the local DMG and checksums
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
if git show-ref --verify --quiet "refs/tags/$tag"; then
  die "local tag already exists: $tag"
else
  [ "$?" -eq 1 ] || die "unable to check local tags for $tag"
fi
[ -z "$(git status --porcelain)" ] || die 'git worktree is dirty; commit all changes before releasing'
plist_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/Resources/Info.plist")"
[ "$plist_ver" = "$short_ver" ] || die "app/Resources/Info.plist has '$plist_ver', expected '$short_ver'"
if git ls-remote --exit-code --tags --refs origin "refs/tags/$tag" >/dev/null; then
  die "remote tag already exists: $tag"
else
  [ "$?" -eq 2 ] || die "unable to check remote tags for $tag"
fi
[ -z "${CCH_ALLOW_ADHOC+x}" ] || die 'CCH_ALLOW_ADHOC is forbidden for releases'
identity="${CODESIGN_IDENTITY:-}"
if [[ "$identity" != "Developer ID Application" && "$identity" != "Developer ID Application: "?* &&
      ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
  die 'CODESIGN_IDENTITY must select a Developer ID Application certificate'
fi
[ -n "${NOTARY_PROFILE:-}" ] || die 'NOTARY_PROFILE is required'

mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
name="cchouse-$tag-arm64.dmg"
final="$out/$name"
sums="$out/SHA256SUMS"
sum_lock="$out/.SHA256SUMS.lock"
[ ! -e "$final" ] && [ ! -L "$final" ] || die 'output already exists'
work="$(mktemp -d "$out/.cch-release.XXXXXX")"
dmg="$work/candidate.dmg"
mnt=""
build_work=""
locked=no
publishing=no
cleanup() {
  local status=$?
  if [ -n "$mnt" ]; then
    if hdiutil detach "$mnt" -quiet; then mnt=""; else
      echo "release: could not detach $mnt" >&2
      status=1
    fi
  fi
  if [ "$publishing" = yes ] && [ -f "$work/SHA256SUMS" ] && [ "$final" -ef "$dmg" ]; then
    rm -f -- "$final" || status=1
  fi
  if [ "$locked" = yes ]; then rmdir "$sum_lock" || status=1; fi
  if [ -z "$mnt" ]; then rm -rf -- "$work" || status=1; fi
  if [ -n "$build_work" ]; then rm -rf -- "$build_work" || status=1; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

echo "== 1/5: clean Rust build"
build_work="$(mktemp -d /tmp/cch-release-build.XXXXXX)"
rust_target="$build_work/target"
marker="$build_work/rust-build-start"
touch "$marker"
encoded_flags="$(printf '%s\037%s\037%s' "--remap-path-prefix=$HOME=/home" "--remap-path-prefix=$ROOT=/src" "--remap-path-prefix=$build_work=/release")"
CARGO_ENCODED_RUSTFLAGS="$encoded_flags" cargo build --manifest-path "$ROOT/rust/Cargo.toml" --locked --release --target aarch64-apple-darwin \
  --target-dir "$rust_target" --package cch-gateway --package cch-nethelper --lib --bins
export CCH_GATEWAY_LIB_DIR="$rust_target/aarch64-apple-darwin/release"
export CCH_RELEASE_BUILD_MARKER="$marker"

export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"

echo "== 2/5: tests & privacy audit"
CCHOUSE_HOME="$build_work/test-home" bash "$ROOT/scripts/release-test-stage.sh"

echo "== 3/5: fresh app build ($short_ver)"
bash "$ROOT/app/scripts/build-app.sh" --release
built_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/build/cchouse.app/Contents/Info.plist")"
[ "$built_ver" = "$short_ver" ] || die "freshly built app has '$built_ver', expected '$short_ver'"

echo "== 4/5: sign, notarize & stage DMG"
bash "$ROOT/scripts/build-dmg.sh" "$tag" --out "$work/package"
mv "$work/package/$name" "$dmg"

echo "== 5/5: verify mounted DMG and smoke-test base scenarios"
mountpoint="$work/mount"
mkdir "$mountpoint"
hdiutil attach "$dmg" -readonly -nobrowse -mountpoint "$mountpoint" -quiet
mnt="$mountpoint"
bundled_app="$mnt/cchouse.app"
dmg_plist="$bundled_app/Contents/Info.plist"
dmg_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$dmg_plist")"
[ "$dmg_ver" = "$short_ver" ] || die "DMG contains stale app version '$dmg_ver', expected '$short_ver'"
expected_commit="$(git rev-parse --short HEAD)"
dmg_commit="$(/usr/libexec/PlistBuddy -c 'Print :CCHGitCommit' "$dmg_plist")" || die 'DMG app has no CCHGitCommit'
[ "$dmg_commit" = "$expected_commit" ] || die "DMG contains app commit '$dmg_commit', expected '$expected_commit'"
developer_id='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
codesign --verify --deep --strict -R="$developer_id" "$bundled_app"
codesign --verify -R="$developer_id" "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
bash "$ROOT/scripts/release-smoke.sh" "$bundled_app" | tee "$work/release-smoke.log"
hdiutil detach "$mnt" -quiet
mnt=""

digest="$(shasum -a 256 "$dmg")"
mkdir "$sum_lock" || die 'SHA256SUMS is being updated by another packager'
locked=yes
[ ! -e "$final" ] && [ ! -L "$final" ] || die 'output already exists'
[ ! -L "$sums" ] && { [ ! -e "$sums" ] || [ -f "$sums" ]; } || die 'SHA256SUMS must be a regular file'
if [ -f "$sums" ]; then
  LC_ALL=C awk -v asset="$name" '{ entry = $2; sub(/^\*/, "", entry); if (entry != asset) print }' "$sums" > "$work/SHA256SUMS"
fi
printf '%s  %s\n' "${digest%% *}" "$name" >> "$work/SHA256SUMS"
# Link the verified image without replacing an existing name, then commit the checksum atomically.
mv -f "$work/release-smoke.log" "$out/release-smoke.log"
publishing=yes
ln -h "$dmg" "$final"
mv -f "$work/SHA256SUMS" "$sums"
publishing=no
echo "verified DMG $final: cchouse.app $dmg_ver ($dmg_commit), SHA-256 ${digest%% *}"
