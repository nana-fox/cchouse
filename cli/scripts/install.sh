#!/usr/bin/env bash
# Links both command names to the bundled CLI (or this package's release build).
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
if [ -w /usr/local/bin ]; then
  runner=(/bin/sh)
else
  runner=(sudo /bin/sh)
fi
"${runner[@]}" -s -- "$SRC" /usr/local/bin/cch /usr/local/bin/cch-claude <<'SH'
set -eu
src=$1
shift
for dest do
  if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then continue; fi
  if [ -L "$dest" ]; then
    target=$(/usr/bin/readlink -n "$dest" && printf '.')
    target=${target%.}
    case "$target" in
      /*) ;;
      *) target="${dest%/*}/$target" ;;
    esac
    if [ "$target" = "$src" ]; then continue; fi
    case "$target" in
      */[Cc][Cc][Hh][Oo][Uu][Ss][Ee]*.[Aa][Pp][Pp]/Contents/Resources/bin/cch|*/cli/.build/*/cch) continue ;;
    esac
  fi
  printf 'Existing entry preserved: %s\n' "$dest" >&2
  exit 1
done
for dest do
  /bin/ln -sfh "$src" "$dest"
done
SH
echo "cch, cch-claude → $SRC"
