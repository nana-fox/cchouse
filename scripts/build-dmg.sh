#!/usr/bin/env bash
# Package a copy of the arm64 app; the original app and signature stay intact.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "build-dmg: $*" >&2; exit 1; }
usage() { echo 'usage: build-dmg.sh VERSION [--out DIR] [--app PATH]'; }
[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="$1"; shift
[[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die 'invalid version'
out="$ROOT/dist"
app="$ROOT/app/build/cchouse.app"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out|--app)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a path"
      if [ "$1" = --out ]; then out="$2"; else app="$2"; fi
      shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
[ "$(uname -s)" = Darwin ] || die 'macOS required'
identity="${CODESIGN_IDENTITY:--}"
profile="${NOTARY_PROFILE:-}"
if [ -n "$profile" ] && [ "$identity" = - ]; then
  die 'NOTARY_PROFILE requires a Developer ID Application CODESIGN_IDENTITY'
fi

main="$app/Contents/MacOS/cchouse"
[ -f "$main" ] && [ "$(lipo -archs "$main")" = arm64 ] || die 'missing arm64 app; first build app/build/cchouse.app'
for notice in LICENSE THIRD_PARTY_NOTICES.md; do
  [ -f "$ROOT/$notice" ] && [ ! -L "$ROOT/$notice" ] || die "missing repository $notice"
done
codesign --verify --deep --strict "$app"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
name="cchouse-$version-arm64.dmg"
[ ! -e "$out/$name" ] && [ ! -L "$out/$name" ] || die 'output already exists'
work="$(mktemp -d "$out/.cch-dmg.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir "$work/payload"
stage_app="$work/payload/cchouse.app"
ditto "$app" "$stage_app"
ln -s /Applications "$work/payload/Applications"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$work/payload/"

timestamp=(--timestamp=none)
[ "$identity" = - ] || timestamp=(--timestamp)
for helper in cch cch-nethelper xray; do
  binary="$stage_app/Contents/Resources/bin/$helper"
  [ -f "$binary" ] && [ ! -L "$binary" ] && [ "$(lipo -archs "$binary")" = arm64 ] || die "missing arm64 $helper"
  codesign --force --sign "$identity" --options runtime "${timestamp[@]}" "$binary"
done
codesign --force --sign "$identity" --options runtime "${timestamp[@]}" \
  --entitlements "$ROOT/app/Resources/cchouse.entitlements" "$stage_app"
codesign --verify --deep --strict "$stage_app"

dmg="$work/$name"
hdiutil create -quiet -volname cchouse -srcfolder "$work/payload" -format UDZO "$dmg"
codesign --force --sign "$identity" "${timestamp[@]}" "$dmg"
if [ -n "$profile" ]; then
  xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
fi
codesign --verify "$dmg"
hdiutil verify "$dmg" >/dev/null
ln "$dmg" "$out/$name"
printf '%s\n' "$out/$name"
