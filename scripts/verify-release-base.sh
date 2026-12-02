#!/usr/bin/env bash
# Verify the App-pinned published runtime archive and measure the installed allocation.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
test_app=no
if [ "${1:-}" = --test-app ]; then test_app=yes; shift; fi
if [ "$#" -gt 1 ]; then echo 'usage: verify-release-base.sh [--test-app] [INFO_PLIST]' >&2; exit 2; fi
info="${1:-$ROOT/app/Resources/Info.plist}"
release_tool="$ROOT/guest-image/scripts/release-base.py"
metadata="$(python3 -I - "$info" <<'PY'
import plistlib
import re
import sys

with open(sys.argv[1], "rb") as stream:
    config = plistlib.load(stream)
root = "https://github.com/nana-fox/cchouse/releases/download/"
url, digest = config.get("CCHBaseURL"), config.get("CCHBaseSHA256")
tag = r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?"
if not isinstance(url, str) or not re.fullmatch(re.escape(root) + rf"({tag})/cchouse-base-\1-arm64\.tar\.zst", url):
    sys.exit("verify-release-base: invalid official CCHBaseURL")
if not isinstance(digest, str) or not re.fullmatch("[0-9a-fA-F]{64}", digest):
    sys.exit("verify-release-base: invalid App SHA-256 pin")
print(url)
print(digest.lower())
PY
)"
url="${metadata%%$'\n'*}"
pin="${metadata#*$'\n'}"
name="${url##*/}"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cch-release-base.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

download() {
  curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 600 \
    --proto '=https' --proto-redir '=https' --output "$2" "$1"
}
download "${url%/*}/SHA256SUMS" "$work/SHA256SUMS"
python3 -I - "$release_tool" "$work/SHA256SUMS" "$name" "$pin" <<'PY'
from pathlib import Path
import runpy
import sys

expected_checksum = runpy.run_path(sys.argv[1])["expected_checksum"]
try:
    published = expected_checksum(Path(sys.argv[2]), sys.argv[3])
except (OSError, ValueError):
    sys.exit("verify-release-base: missing or invalid published SHA-256 record")
if published != sys.argv[4]:
    sys.exit("verify-release-base: published SHA-256 disagrees with the App pin")
PY
download "$url" "$work/$name"
bash "$ROOT/scripts/base-unpack.sh" "$work/$name" --sha256 "$work/SHA256SUMS" --out "$work/base" >/dev/null
version="${url%/*}"
printf 'Verified published SHA-256 for %s\n' "${version##*/}"

# st_blocks uses 512-byte sectors. du also covers the EFI and manifest alongside the raw disk.
python3 -I - "$work/base" <<'PY'
from pathlib import Path
import subprocess
import sys

base = Path(sys.argv[1])
disk = (base / "debian13-arm64.raw").stat()
allocated = disk.st_blocks * 512
du_kib = int(subprocess.check_output(["/usr/bin/du", "-sk", base], text=True).split()[0])
print(f"base disk: logical={disk.st_size} B, st_blocks={disk.st_blocks}, allocated={allocated} B, du -sk={du_kib} KiB")
# The current official 12 GiB disk allocates about 5.1 GiB when extracted with sparse support.
# Leave headroom for allocation granularity while catching the 8.93 GiB expansion in Issue #1.
if not (0 < allocated * 2 <= disk.st_size and 0 < du_kib * 1024 <= 6 * 1024**3):
    sys.exit("verify-release-base: allocation exceeds the sparse disk or 6 GiB directory budget")
PY
if [ "$test_app" = yes ]; then
  # Keep the verified archive, but release the shell extraction before the App allocates its copy.
  rm -r -- "$work/base"
  CCH_OFFICIAL_BASE_ARCHIVE="$work/$name" CCH_OFFICIAL_BASE_SHA256="$pin" \
    "$ROOT/scripts/ci-native.sh" app-base
fi
