#!/usr/bin/env bash
# Installs `cch` as /usr/local/bin/cch → the copy bundled in cchouse.app (or this package's release build).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:-}"
if [ -z "$SRC" ]; then
  for c in "/Applications/cchouse.app/Contents/Resources/bin/cch" "$HERE/../app/build/cchouse.app/Contents/Resources/bin/cch"; do
    [ -x "$c" ] && { SRC="$c"; break; }
  done
fi
if [ -z "$SRC" ]; then
  (cd "$HERE" && swift build -c release --arch arm64)
  SRC="$(cd "$HERE" && swift build -c release --arch arm64 --show-bin-path)/cch"
  codesign --force --sign - "$SRC"
fi
SRC="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
DEST=/usr/local/bin/cch
if [ -w "$(dirname "$DEST")" ]; then ln -sf "$SRC" "$DEST"; else sudo ln -sf "$SRC" "$DEST"; fi
echo "cch → $SRC"
