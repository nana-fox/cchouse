#!/usr/bin/env bash
# Run the packaged app against an empty root, an outdated fixture, and the installed official base.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "$#" -eq 1 ] || { echo 'usage: release-smoke.sh MOUNTED_APP' >&2; exit 2; }
app="$1"
work="$(mktemp -d /tmp/cch-release-smoke.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

url="$(python3 -I - "$app/Contents/Info.plist" <<'PY'
import plistlib
import re
import sys

with open(sys.argv[1], "rb") as stream:
    config = plistlib.load(stream)
url, digest = config.get("CCHBaseURL"), config.get("CCHBaseSHA256")
root = "https://github.com/nana-fox/cchouse/releases/download/"
tag = r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?"
if not isinstance(url, str) or not re.fullmatch(re.escape(root) + rf"({tag})/cchouse-base-\1-arm64\.tar\.zst", url):
    sys.exit("release-smoke: invalid official CCHBaseURL")
if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", digest):
    sys.exit("release-smoke: invalid official CCHBaseSHA256")
print(url)
PY
)"
archive="$work/${url##*/}"
curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 600 \
  --proto '=https' --proto-redir '=https' --output "$archive" "$url"
for scenario in "fresh" "outdated" "retain"; do
  "$app/Contents/MacOS/cchouse" --release-base-smoke "$archive" "$scenario"
done

# Exercise the official archive XCTest with exactly the archive mounted-app smoke used.
pin="$(/usr/libexec/PlistBuddy -c 'Print :CCHBaseSHA256' "$app/Contents/Info.plist")"
if ! CCH_OFFICIAL_BASE_ARCHIVE="$archive" CCH_OFFICIAL_BASE_SHA256="$pin" \
     bash "$ROOT/scripts/ci-native.sh" app-base >"$work/official-app-test.log" 2>&1; then
  cat "$work/official-app-test.log" >&2
  exit 1
fi
printf 'PASS testOfficialArchiveInstallsSparse\n'
