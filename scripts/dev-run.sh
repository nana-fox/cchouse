#!/usr/bin/env bash
# Local fast loop, never for publishing: builds app/build/cchouse-dev.app (bundle id com.cchouse.app.dev) and
# launches it on its own data root. Rust goes to rust/target/dev, so ci-native.sh / release.sh flags never force
# a full rebuild here (and the other way round). Nothing is downloaded except the pinned Xray archive on first use.
#   --release      Swift release configuration (incremental, no -warnings-as-errors) for network/performance checks
#   --home DIR     data root, default ~/Library/Application Support/cchouse-dev; the release data root is refused
#   --no-build     launch the existing build
#   --no-launch    build (and prepare the data root) only
# A new or empty data root is seeded with APFS clones (cp -c) of the release root's base/ (when it matches the
# bundled runtime-manifest.json disk_id) and claude-bin/. accounts/, secrets/ and state.json are never read.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "dev-run: $*" >&2; exit 1; }
usage='usage: dev-run.sh [--release] [--home DIR] [--no-build] [--no-launch]'

config=debug build=yes launch=yes
home="$HOME/Library/Application Support/cchouse-dev"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release) config=release ;;
    --home) [ "$#" -ge 2 ] && [ -n "$2" ] || die "$usage"; home="$2"; shift ;;
    --no-build) build=no ;;
    --no-launch) launch=no ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) die "$usage" ;;
  esac
  shift
done
[ "$(uname -m)" = arm64 ] || die 'an Apple Silicon Mac is required'

# The release data root, its children and anything resolving into it are refused (and so is a root that holds it).
official="$HOME/Library/Application Support/cchouse"
real() { python3 -I -c 'import os, sys; print(os.path.realpath(os.path.abspath(os.path.expanduser(sys.argv[1]))))' "$1"; }
home="$(real "$home")"
official_real="$(real "$official")"
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; } # APFS is case-insensitive by default
h="$(lower "$home")" o="$(lower "$official_real")"
case "$h/" in "$o/"*) die "refusing the release data root: $home" ;; esac
case "$o/" in "$h/"*) die "refusing a data root that contains the release data root: $home" ;; esac

# Seeds a new or empty data root. The release root is only read; every copy is a clone into a staging directory.
seed_home() {
  if [ -e "$home" ] || [ -L "$home" ]; then
    [ -d "$home" ] && [ ! -L "$home" ] || return 0
    [ -z "$(ls -A "$home" | grep -vxE '\.DS_Store|\.localized' || true)" ] || return 0
  fi
  [ -d "$official" ] || return 0
  local want have stage parent seeded=()
  want="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["disk_id"])' "$ROOT/app/Resources/runtime-manifest.json")"
  have="$(python3 -I -c '
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("disk_id", ""))
except Exception:
    print("")
' "$official/base/manifest.json" 2>/dev/null || true)"
  parent="$(dirname "$home")"
  mkdir -p "$parent"
  stage="$(mktemp -d "$parent/.cchouse-dev-seed.XXXXXX")"
  chmod 0700 "$stage"
  if [ -n "$have" ] && [ "$have" = "$want" ]; then
    mkdir -m 0700 "$stage/base"
    if cp -c "$official/base/debian13-arm64.raw" "$official/base/debian13-arm64.efi" \
         "$official/base/manifest.json" "$stage/base/" 2>/dev/null; then
      seeded+=(base)
    else
      rm -rf "$stage/base"
      echo 'dev-run: could not clone base/ (not APFS?); the App will download it' >&2
    fi
  else
    echo 'dev-run: release base/ does not match the bundled runtime; the App will download it' >&2
  fi
  if [ -f "$official/claude-bin/current" ] && [ -d "$official/claude-bin/versions" ]; then
    mkdir "$stage/claude-bin"
    if cp -c "$official/claude-bin/current" "$stage/claude-bin/" 2>/dev/null &&
       cp -cR "$official/claude-bin/versions" "$stage/claude-bin/" 2>/dev/null; then
      seeded+=(claude-bin)
    else
      rm -rf "$stage/claude-bin"
    fi
  fi
  if [ "${#seeded[@]}" -eq 0 ]; then rm -rf "$stage"; return 0; fi
  printf '3\n' > "$stage/layout-version"
  chmod 0600 "$stage/layout-version"
  if [ -d "$home" ]; then
    rm -f "$home/.DS_Store" "$home/.localized"
    rmdir "$home" 2>/dev/null || { rm -rf "$stage"; return 0; }
  fi
  mv "$stage" "$home" || { rm -rf "$stage"; die "could not create $home"; }
  echo "dev-run: seeded $home with ${seeded[*]} (APFS clones)"
}
seed_home

APP="$ROOT/app/build/cchouse-dev.app"
if [ "$build" = yes ]; then
  start="$SECONDS"
  command -v cargo >/dev/null || die 'cargo is required'
  sysroot="$(rustc --print sysroot)" host="$(rustc -vV | awk '/^host: / {print $2}')"
  [ -d "$sysroot/lib/rustlib/aarch64-unknown-linux-musl" ] ||
    die 'missing Rust target aarch64-unknown-linux-musl (run: rustup target add aarch64-unknown-linux-musl)'
  [ -x "$sysroot/lib/rustlib/$host/bin/rust-lld" ] || die 'rust-lld is missing from the active Rust toolchain'
  target="$ROOT/rust/target/dev"
  # Fixed flags and no CCH_GUESTD_BUILD (guestd reports "dev"): a new commit alone rebuilds nothing.
  rust_env=(env -u RUSTFLAGS -u CCH_GUESTD_BUILD CARGO_TERM_COLOR=never MACOSX_DEPLOYMENT_TARGET=14.0
            CARGO_PROFILE_RELEASE_STRIP=none)
  cargo_args=(--manifest-path "$ROOT/rust/Cargo.toml" --locked --release)
  "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS= cargo build "${cargo_args[@]}" --target-dir "$target" \
    --package cch-gateway --package cch-nethelper --lib --bins
  "${rust_env[@]}" CARGO_ENCODED_RUSTFLAGS=-Clinker=rust-lld cargo build "${cargo_args[@]}" \
    --target aarch64-unknown-linux-musl --target-dir "$target/linux" --package cch-guestd --bins
  CCH_GATEWAY_LIB_DIR="$target/release" \
    CCH_GUESTD_DIR="$target/linux/aarch64-unknown-linux-musl/release" \
    CCH_DEV_CONFIGURATION="$config" bash "$ROOT/app/scripts/build-app.sh" --dev
  echo "dev-run: build took $((SECONDS - start)) s ($config)"
fi
if [ "$launch" = yes ]; then
  [ -d "$APP" ] || die "missing $APP (run without --no-build)"
  # Debug-only overrides (custom Xray, helper or secret store) never reach the dev App from this shell.
  env -u CCH_XRAY -u CCH_NETHELPER -u CCH_SECRET_STORE CCHOUSE_HOME="$home" \
    /usr/bin/open -n --env CCHOUSE_HOME="$home" -a "$APP"
  echo "dev-run: launched $APP (CCHOUSE_HOME=$home)"
fi
