#!/usr/bin/env bash
# Sourced by guest-image/build.sh (and its test). Data-root guard, same rules as cchouse.app
# (CCHCore DataLayout): never write into an old cchouse-cli tree or an unmarked non-empty
# directory; a missing/empty root is created 0700 with layout-version=3 (0600).
guard_data_root() {
  check_data_root "$1"
  [ -f "$1/layout-version" ] && return 0
  mkdir -p "$1" && chmod 700 "$1"
  ( umask 077; printf '3\n' > "$1/layout-version" )
}

# Read-only half of guard_data_root: exit 1 unless ROOT is missing, empty, or marked layout-version=3
# without cchouse-cli traces. Never writes.
check_data_root() {
  local root="$1" n
  if [ -e "$root" ] && [ ! -d "$root" ]; then echo "data root $root is not a directory" >&2; exit 1; fi
  if [ -d "$root" ]; then
    if [ -e "$root/front.env" ] || compgen -G "$root/*/instance.env" >/dev/null; then
      echo "refusing $root: old cchouse-cli data (front.env / */instance.env). Back it up or move it away first, or set CCHOUSE_HOME to a new empty directory." >&2; exit 1
    fi
    if [ -f "$root/layout-version" ]; then
      case "$(awk '{data = data $0 "\n"} END {sub(/^[[:space:]]+/, "", data); sub(/[[:space:]]+$/, "", data); printf "%s", data}' "$root/layout-version")" in
        3) ;;
        *) echo "refusing $root: unsupported layout-version" >&2; exit 1 ;;
      esac
      return 0
    fi
    n="$(find "$root" -mindepth 1 -maxdepth 1 ! -name .DS_Store ! -name .localized | head -n1)"
    [ -z "$n" ] || { echo "refusing $root: not empty and has no layout-version marker. Back it up or move it away first, or set CCHOUSE_HOME to a new empty directory." >&2; exit 1; }
  fi
  return 0
}

# canon PATH → absolute path with the deepest existing ancestor's symlinks resolved.
canon_path() {
  local p="$1" a rest=""
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  a="$p"
  while [ ! -d "$a" ]; do rest="/$(basename "$a")$rest"; a="$(dirname "$a")"; done
  printf '%s' "$(cd "$a" && pwd -P)$rest"
}

# `build.sh --out DIR`: an explicit output directory gets the same protection as the data root.
# Refuses (exit 1, nothing written) when DIR or any ancestor looks like cchouse-cli data
# (front.env, */instance.env, a path component named like cchouse-cli), when an ancestor marked
# with layout-version fails guard_data_root, when DIR lies inside an explicit CCHOUSE_HOME (or the
# default root) that is non-empty without a marker, or when DIR already holds anything but a previous export.
guard_out_dir() {
  local out="$1" abs a n name root r
  [ -n "$out" ] || { echo "--out needs a directory" >&2; exit 1; }
  if [ -e "$out" ] && [ ! -d "$out" ]; then echo "refusing --out $out: not a directory" >&2; exit 1; fi
  case "$out" in /*) abs="$out" ;; *) abs="$PWD/$out" ;; esac
  # Canonicalize the deepest existing ancestor (symlinks such as /tmp → /private/tmp resolved).
  abs="$(canon_path "$abs")"
  # Inside a cchouse data root (explicit CCHOUSE_HOME or the default one): that root must itself pass
  # the data-root rules — a non-empty root without layout-version is refused like build.sh's default path.
  for root in ${CCHOUSE_HOME:+"$CCHOUSE_HOME"} "$HOME/Library/Application Support/cchouse"; do
    r="$(canon_path "$root")"
    case "$abs/" in
      "$r"/*) ( check_data_root "$r" ) || { echo "refusing --out $out: data root $r is not a usable cchouse root" >&2; exit 1; } ;;
    esac
  done
  case "/$abs/" in
    *cchouse-cli*) echo "refusing --out $out: path is inside old cchouse-cli data" >&2; exit 1 ;;
  esac
  a="$abs"
  while :; do
    if [ -d "$a" ]; then
      if [ -e "$a/front.env" ] || [ -e "$a/instance.env" ] || compgen -G "$a/*/instance.env" >/dev/null; then
        echo "refusing --out $out: $a holds old cchouse-cli data (front.env / instance.env)" >&2; exit 1
      fi
      if [ -f "$a/layout-version" ]; then
        ( guard_data_root "$a" ) || { echo "refusing --out $out: data root $a is not usable" >&2; exit 1; }
      fi
    fi
    [ "$a" = / ] && break
    a="$(dirname "$a")"
  done
  if [ -d "$abs" ]; then
    while IFS= read -r n; do
      name="$(basename "$n")"
      case "$name" in
        debian13-arm64.raw|debian13-arm64.efi|manifest.json|.staging|.DS_Store) ;;
        *) echo "refusing --out $out: not empty and not a previous image export ($name)" >&2; exit 1 ;;
      esac
    done < <(find "$abs" -mindepth 1 -maxdepth 1)
  fi
  OUT_ABS="$abs"
}
