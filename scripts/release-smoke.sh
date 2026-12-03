#!/usr/bin/env bash
# Run production base setup on a packaged app in isolated scratch data roots.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-smoke: $*" >&2; exit 1; }
dmg="" previous="" receipt="" mounted=""
case "$#" in
  1) app="$1" ;;
  6) [ "$1" = --dmg ] && [ "$3" = --previous-plist ] && [ "$5" = --receipt ] ||
       die 'expected --dmg IMAGE --previous-plist PLIST --receipt FILE'
     dmg="$2"; previous="$4"; receipt="$6" ;;
  *) die 'usage: release-smoke.sh MOUNTED_APP | --dmg IMAGE --previous-plist PLIST --receipt FILE' ;;
esac
work="$(mktemp -d /tmp/cch-release-smoke.XXXXXX)"
work="$(cd "$work" && pwd -P)"
cleanup() {
  local rc=$? mounts
  trap '' HUP INT TERM
  if [ -n "$mounted" ] && ! hdiutil detach "$mounted" -quiet; then
    mounts="$(mount)" || die 'could not inspect mounts; retained the scratch directory'
    [[ "$mounts" != *" on $mounted ("* ]] || die 'could not detach DMG; retained the scratch directory'
  fi
  rm -rf -- "$work" || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

sha256() { shasum -a 256 <"$1" | awk '{print $1}'; }
base_pin() {
  python3 -I - "$1" "$dmg" <<'PY'
import plistlib
import re
import sys

with open(sys.argv[1], "rb") as stream:
    config = plistlib.load(stream)
url, digest, version = (config.get(key) for key in ("CCHBaseURL", "CCHBaseSHA256", "CCHBaseVersion"))
root = "https://github.com/nana-fox/cchouse/releases/download/"
tag = r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?"
if not isinstance(url, str) or not re.fullmatch(re.escape(root) + rf"({tag})/cchouse-base-\1-arm64\.tar\.zst", url):
    sys.exit("release-smoke: invalid official CCHBaseURL")
if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", digest):
    sys.exit("release-smoke: invalid official CCHBaseSHA256")
if sys.argv[2]:
    if not isinstance(version, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", version):
        sys.exit("release-smoke: invalid official CCHBaseVersion")
else:
    version = ""
print(url, digest.lower(), version, sep="\t")
PY
}
download() {
  curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 600 \
    --proto '=https' --proto-redir '=https' --output "$2" "$1"
  [ "$(sha256 "$2")" = "$3" ] || die 'official archive SHA-256 mismatch'
}
if [ -n "$dmg" ]; then
  digest="$(sha256 "$dmg")"
  mountpoint="$work/volume"
  mkdir "$mountpoint"
  mounted="$mountpoint"
  hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet
  app="$mounted/cchouse.app"
fi
info="$app/Contents/Info.plist"
pins="$(base_pin "$info")"
IFS=$'\t' read -r url pin version <<<"$pins"
archive="$work/${url##*/}"
download "$url" "$archive" "$pin"

if [ -n "$dmg" ]; then
  previous_pins="$(base_pin "$previous")"
  IFS=$'\t' read -r previous_url previous_pin previous_version <<<"$previous_pins"
  previous_archive="$archive"
  disposition=retained
  if [ "$previous_pin" != "$pin" ]; then
    mkdir "$work/previous"
    previous_archive="$work/previous/${previous_url##*/}"
    download "$previous_url" "$previous_archive" "$previous_pin"
    disposition=updated
  fi
  commit="$(/usr/libexec/PlistBuddy -c 'Print :CCHGitCommit' "$info")"
  [[ "$commit" =~ ^[a-f0-9]{40}$ ]] || die 'invalid candidate commit'
  binary="$app/Contents/MacOS/cchouse"
  "$binary" --release-base-smoke "$archive" fresh
  "$binary" --release-base-smoke "$archive" previous "$previous_archive" "$previous_pin" "$previous_version"
  hdiutil detach "$mounted" -quiet || die 'could not detach the candidate cleanly'
  mounted=""
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'DMG changed during smoke'
  python3 -I - "$receipt" "$digest" "$commit" "$pin" "$version" "$previous_pin" "$previous_version" "$disposition" <<'PY'
import json
import os
from pathlib import Path
import sys
import tempfile

receipt, digest, commit, pin, version, previous_pin, previous_version, disposition = sys.argv[1:]
receipt = Path(receipt)
fd, temporary = tempfile.mkstemp(prefix=".release-smoke.", dir=receipt.parent)
try:
    with os.fdopen(fd, "w") as stream:
        json.dump({
            "dmg_sha256": digest,
            "app_commit": commit,
            "base": {"archive_sha256": pin, "version": version},
            "previous_base": {"archive_sha256": previous_pin, "version": previous_version},
            "kind": "official-base-installer-model-smoke",
            "scenarios": {"fresh_base_install": "pass", "previous_official_base": disposition},
        }, stream, indent=2)
        stream.write("\n")
    os.link(temporary, receipt)
finally:
    os.unlink(temporary)
PY
  exit 0
fi

for scenario in fresh outdated retain; do
  "$app/Contents/MacOS/cchouse" --release-base-smoke "$archive" "$scenario"
done
# Exercise the official archive XCTest with exactly the archive mounted-app smoke used.
if ! CCH_OFFICIAL_BASE_ARCHIVE="$archive" CCH_OFFICIAL_BASE_SHA256="$pin" \
     bash "$ROOT/scripts/ci-native.sh" app-base >"$work/official-app-test.log" 2>&1; then
  cat "$work/official-app-test.log" >&2
  exit 1
fi
printf 'PASS testOfficialArchiveInstallsSparse\n'
