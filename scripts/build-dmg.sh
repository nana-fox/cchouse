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
if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]]; then version="v$version"; fi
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
(cd "$ROOT" && "$ROOT/scripts/privacy-audit.sh") || die 'privacy audit failed; packaging stopped'
[ "$(uname -s)" = Darwin ] || die 'macOS required'
identity="${CODESIGN_IDENTITY:--}"
profile="${NOTARY_PROFILE:-}"
if [ "$identity" = - ]; then
  [ "${CCH_ALLOW_ADHOC:-}" = 1 ] && [ -z "$profile" ] ||
    die 'Release packaging requires Developer ID Application CODESIGN_IDENTITY and NOTARY_PROFILE. For local ad-hoc builds only, set CCH_ALLOW_ADHOC=1.'
else
  [ -n "$profile" ] || die 'Developer ID packaging requires NOTARY_PROFILE'
  if [[ "$identity" != "Developer ID Application" && "$identity" != "Developer ID Application: "?* &&
        ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    die 'CODESIGN_IDENTITY must select a Developer ID Application certificate'
  fi
fi

main="$app/Contents/MacOS/cchouse"
[ -f "$main" ] && [ "$(lipo -archs "$main")" = arm64 ] || die 'missing arm64 app; first build app/build/cchouse.app'
app_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null || true)"
expected_ver="${version#v}"
[ "$app_ver" = "$expected_ver" ] || die "stale app bundle: $app has CFBundleShortVersionString='$app_ver', expected '$expected_ver' (run app/scripts/build-app.sh first)"
for notice in LICENSE THIRD_PARTY_NOTICES.md; do
  [ -f "$ROOT/$notice" ] && [ ! -L "$ROOT/$notice" ] || die "missing repository $notice"
done
codesign --verify --deep --strict "$app"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
name="cchouse-$version-arm64.dmg"
[ ! -e "$out/$name" ] && [ ! -L "$out/$name" ] || die 'output already exists'
work="$(mktemp -d "$out/.cch-dmg.XXXXXX")"
sum_lock="$out/.SHA256SUMS.lock"
locked=no
published=no
cleanup() {
  local status=$?
  if [ "$published" = yes ]; then rm -f -- "$out/$name" || status=1; fi
  if [ "$locked" = yes ]; then rmdir "$sum_lock" || status=1; fi
  rm -rf -- "$work" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir "$work/payload"
stage_app="$work/payload/cchouse.app"
ditto "$app" "$stage_app"
"$ROOT/scripts/privacy-audit.sh" --bundle "$stage_app" || die 'staged App privacy audit failed; packaging stopped'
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
if [ "$identity" != - ]; then
  codesign --verify -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$stage_app"
fi

dmg="$work/$name"
hdiutil create -quiet -volname cchouse -srcfolder "$work/payload" -format UDZO "$dmg"
codesign --force --sign "$identity" "${timestamp[@]}" "$dmg"
if [ -n "$profile" ]; then
  codesign --verify "$dmg"
  xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg"
fi
codesign --verify "$dmg"
hdiutil verify "$dmg" >/dev/null

# Hash after signing and stapling. Update the shared release checksum file atomically.
digest="$(shasum -a 256 "$dmg")"
mkdir "$sum_lock" || die 'SHA256SUMS is being updated by another packager; retry after it finishes'
locked=yes
[ ! -e "$out/$name" ] && [ ! -L "$out/$name" ] || die 'output already exists'
sums="$out/SHA256SUMS"
[ ! -L "$sums" ] && { [ ! -e "$sums" ] || [ -f "$sums" ]; } || die 'SHA256SUMS must be a regular file'
if [ -f "$sums" ]; then
  LC_ALL=C awk -v asset="$name" '{ entry = $2; sub(/^\*/, "", entry); if (entry != asset) print }' "$sums" > "$work/SHA256SUMS"
fi
printf '%s  %s\n' "${digest%% *}" "$name" >> "$work/SHA256SUMS"
ln -h "$dmg" "$out/$name"
published=yes
mv -f "$work/SHA256SUMS" "$sums"
published=no
printf '%s\n' "$out/$name" "$sums"
