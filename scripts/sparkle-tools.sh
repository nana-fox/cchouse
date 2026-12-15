#!/usr/bin/env bash
# Fetch and verify the pinned Sparkle 2.10.1 CLI signing tool (sign_update).
# Can be sourced (provides SPARKLE_* constants and ensure_sparkle_sign_update)
# or executed directly to print the verified path to sign_update.

SPARKLE_VERSION="2.10.1"
SPARKLE_ARCHIVE="Sparkle-2.10.1.tar.xz"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz"
SPARKLE_ARCHIVE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
SPARKLE_SIGN_UPDATE_SHA256="43c249771bafc3aa581228abae00731a012d324691b8292860896635050be76b"

_sparkle_die() {
  if declare -F die >/dev/null 2>&1; then
    die "$*"
  fi
  echo "sparkle-tools: $*" >&2
  exit 1
}

_sparkle_sha256() {
  shasum -a 256 <"$1" | awk '{print $1}'
}

ensure_sparkle_sign_update() {
  local dest_dir="${1:-}"
  local root_dir="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  local cache_dir="$root_dir/app/.cache/sparkle/$SPARKLE_VERSION"
  local archive got_archive part cache_bin got_bin extract_dir extracted tmp_bin out_bin

  if [ -n "${CCH_SPARKLE_ARCHIVE:-}" ]; then
    archive="$CCH_SPARKLE_ARCHIVE"
    [ -f "$archive" ] && [ ! -L "$archive" ] ||
      _sparkle_die "Sparkle archive not found: $archive"
  else
    mkdir -p "$cache_dir"
    archive="$cache_dir/$SPARKLE_ARCHIVE"
    if [ ! -f "$archive" ]; then
      echo "sparkle-tools: downloading $SPARKLE_URL" >&2
      part="$(mktemp "$cache_dir/.${SPARKLE_ARCHIVE}.XXXXXX")"
      if ! curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 2 -o "$part" "$SPARKLE_URL"; then
        rm -f -- "$part"
        _sparkle_die "Sparkle archive download failed"
      fi
      got_archive="$(_sparkle_sha256 "$part")"
      if [ "$got_archive" != "$SPARKLE_ARCHIVE_SHA256" ]; then
        rm -f -- "$part"
        _sparkle_die "Sparkle archive SHA-256 mismatch: got $got_archive, want $SPARKLE_ARCHIVE_SHA256 ($SPARKLE_URL)"
      fi
      mv -f "$part" "$archive"
    fi
  fi

  [ -f "$archive" ] && [ ! -L "$archive" ] ||
    _sparkle_die "unexpected Sparkle archive path: $archive"
  got_archive="$(_sparkle_sha256 "$archive")"
  [ "$got_archive" = "$SPARKLE_ARCHIVE_SHA256" ] ||
    _sparkle_die "Sparkle archive SHA-256 mismatch: got $got_archive, want $SPARKLE_ARCHIVE_SHA256 ($archive)"

  mkdir -p "$cache_dir/bin"
  cache_bin="$cache_dir/bin/sign_update"
  if [ -e "$cache_bin" ] || [ -L "$cache_bin" ]; then
    [ -f "$cache_bin" ] && [ ! -L "$cache_bin" ] ||
      _sparkle_die "unexpected cached sign_update entry: $cache_bin"
    got_bin="$(_sparkle_sha256 "$cache_bin")"
    [ "$got_bin" = "$SPARKLE_SIGN_UPDATE_SHA256" ] ||
      _sparkle_die "Sparkle sign_update SHA-256 mismatch: got $got_bin, want $SPARKLE_SIGN_UPDATE_SHA256 ($cache_bin)"
    chmod 0755 "$cache_bin"
  else
    extract_dir="$(mktemp -d "${TMPDIR:-/tmp}/cch-sparkle-extract.XXXXXX")"
    if ! tar -xJf "$archive" -C "$extract_dir" ./bin/sign_update; then
      rm -rf -- "$extract_dir"
      _sparkle_die "failed to extract ./bin/sign_update from $archive"
    fi
    extracted="$extract_dir/bin/sign_update"
    if [ ! -f "$extracted" ] || [ -L "$extracted" ]; then
      rm -rf -- "$extract_dir"
      _sparkle_die "unexpected sign_update entry in $archive"
    fi
    got_bin="$(_sparkle_sha256 "$extracted")"
    if [ "$got_bin" != "$SPARKLE_SIGN_UPDATE_SHA256" ]; then
      rm -rf -- "$extract_dir"
      _sparkle_die "Sparkle sign_update SHA-256 mismatch: got $got_bin, want $SPARKLE_SIGN_UPDATE_SHA256"
    fi
    chmod 0755 "$extracted"
    tmp_bin="$(mktemp "$cache_dir/bin/.sign_update.XXXXXX")"
    cp "$extracted" "$tmp_bin"
    chmod 0755 "$tmp_bin"
    mv -f "$tmp_bin" "$cache_bin"
    rm -rf -- "$extract_dir"
  fi

  if [ -n "$dest_dir" ]; then
    mkdir -p "$dest_dir"
    out_bin="$dest_dir/sign_update"
    cp "$cache_bin" "$out_bin"
    chmod 0755 "$out_bin"
    got_bin="$(_sparkle_sha256 "$out_bin")"
    [ "$got_bin" = "$SPARKLE_SIGN_UPDATE_SHA256" ] ||
      _sparkle_die "Sparkle sign_update SHA-256 mismatch: got $got_bin, want $SPARKLE_SIGN_UPDATE_SHA256"
    printf '%s\n' "$out_bin"
  else
    printf '%s\n' "$cache_bin"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  ensure_sparkle_sign_update "${1:-}"
fi
