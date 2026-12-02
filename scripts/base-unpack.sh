#!/usr/bin/env bash
# Verify the archive before unpacking it (16 GiB limit) into a new or empty base directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$#" = 0 ] || [ "$1" = --help ] || [ "$1" = -h ]; then
  echo 'usage: base-unpack.sh ARCHIVE [--sha256 SHA256SUMS] [--out DIR]'
  echo 'Verifies SHA-256 before extraction and limits unpacked data to 16 GiB.'
  [ "$#" != 0 ]; exit
fi
archive="$1"; shift
sums="$(dirname -- "$archive")/SHA256SUMS"
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --sha256|--out)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "$1 requires a path" >&2; exit 2; }
      if [ "$1" = --out ]; then out="$2"; else sums="$2"; fi
      shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

. "$ROOT/guest-image/scripts/data-root-guard.sh"
data_root="${CCHOUSE_HOME:-$HOME/Library/Application Support/cchouse}"
out="${out:-$data_root/base}"
[ ! -L "$out" ] || { echo 'base-unpack: output cannot be a symlink' >&2; exit 1; }
guard_out_dir "$out"
base_abs="$(canon_path "$data_root/base")"
if [ "$OUT_ABS" = "$base_abs" ]; then
  check_data_root "$data_root"
  exec python3 -I "$ROOT/guest-image/scripts/release-base.py" unpack "$archive" --sha256 "$sums" --out "$OUT_ABS" --prepare-layout
fi
exec python3 -I "$ROOT/guest-image/scripts/release-base.py" unpack "$archive" --sha256 "$sums" --out "$OUT_ABS"
