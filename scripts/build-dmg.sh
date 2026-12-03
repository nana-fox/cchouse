#!/usr/bin/env bash
# Package a local development copy of the arm64 app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "build-dmg: $*" >&2; exit 1; }
usage() { echo 'usage: build-dmg.sh VERSION [--out DIR] [--app PATH]'; }

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="${1#v}"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die 'invalid version'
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
. "$ROOT/scripts/dmg-package.sh"
identity="${CODESIGN_IDENTITY:--}"
[ -z "${NOTARY_PROFILE:-}" ] || die 'notarization is available through release.sh --publish'
[ "$identity" = - ] || die 'only ad-hoc signing is allowed here; use release.sh --publish'
[ "${CCH_ALLOW_ADHOC:-}" = 1 ] || die 'set CCH_ALLOW_ADHOC=1 for local ad-hoc builds'
app_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null || true)"
[ "$app_ver" = "$version" ] || die "stale app bundle: has '$app_ver', expected '$version' (run app/scripts/build-app.sh first)"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
name="cchouse-v$version-arm64-dev.dmg"
[ ! -e "$out/$name" ] && [ ! -L "$out/$name" ] || die 'output already exists'
work="$(mktemp -d "$out/.cch-dmg.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
package_dmg "$app" "$work/$name" "$work/payload" "$identity" '' :
ln -h "$work/$name" "$out/$name"
printf '%s\n' "$out/$name"
