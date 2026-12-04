#!/usr/bin/env bash
# Shared locked native build for push tests and the latest-Xcode release compile.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
mode="${1:-}"
case "$mode" in
  test|build) ;;
  app-base)
    if [ ! -f "${CCH_OFFICIAL_BASE_ARCHIVE:-}" ] || [ -z "${CCH_OFFICIAL_BASE_SHA256:-}" ]; then
      echo 'ci-native: app-base needs the downloaded archive and its pinned SHA-256' >&2
      exit 2
    fi ;;
  *) echo 'usage: ci-native.sh test|build|app-base' >&2; exit 2 ;;
esac
if [ "$(uname -m)" != arm64 ]; then
  echo 'ci-native: an Apple Silicon arm64 runner is required' >&2
  exit 1
fi

unset CARGO_ENCODED_RUSTFLAGS
export RUSTFLAGS='-D warnings' CARGO_TERM_COLOR=never MACOSX_DEPLOYMENT_TARGET=14.0
# Match the release builder: stripping host proc-macro dylibs can make dyld reject
# their LINKEDIT layout on newer macOS, before the actual workspace build runs.
export CARGO_PROFILE_RELEASE_STRIP=none
if [ "$mode" != app-base ]; then
  rustup component add clippy
  rustup target add aarch64-unknown-linux-musl
fi
if [ "$mode" = app-base ] && [ -n "${CCH_GATEWAY_LIB_DIR:-}" ]; then
  export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
  if [ ! -f "$CCH_GATEWAY_LIB_DIR/libcch_gateway.a" ] || [ ! -x "$CCH_NETHELPER" ]; then
    echo 'ci-native: app-base needs the freshly built Rust library and nethelper' >&2
    exit 1
  fi
else
  export CCH_NETHELPER="$ROOT/rust/target/release/cch-nethelper"
  cargo build --manifest-path rust/Cargo.toml --workspace --locked --release
fi
if [ "$mode" = test ]; then
  cargo clippy --manifest-path rust/Cargo.toml --workspace --locked --all-targets -- -D warnings
  cargo test --manifest-path rust/Cargo.toml --workspace --locked --release
fi

if [ "$mode" != app-base ]; then
  (
    export CCH_GUESTD_BUILD="$(git rev-parse --verify HEAD)"
    CARGO_ENCODED_RUSTFLAGS="$(printf '%s\037%s\037%s\037%s\037%s' '-Dwarnings' '-Clinker=rust-lld' \
      "--remap-path-prefix=$HOME=/build" "--remap-path-prefix=$ROOT=/src" \
      "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry=/deps")"
    export CARGO_ENCODED_RUSTFLAGS
    guest_target=(--manifest-path rust/Cargo.toml --locked -p cch-guestd
                  --target aarch64-unknown-linux-musl --target-dir rust/target/linux)
    cargo clippy "${guest_target[@]}" --all-targets -- -D warnings
    cargo build "${guest_target[@]}" --release --bins
  )
fi

run_swift() {
  local package="$1" cache_hit="$2" before start="$SECONDS" action="$mode"
  local options=(--force-resolved-versions --disable-index-store
                 -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings)
  local runner=(swift)
  before="$(shasum -a 256 "$package/Package.resolved")"
  if [ "$mode" = build ]; then
    options+=(--configuration release)
  elif [ "$mode" = app-base ]; then
    action=test
    options+=(--filter testOfficialArchiveInstallsSparse)
  elif [ "$cache_hit" = true ]; then
    # This signal is only set for an exact toolchain/locks/sources key, never for a restore prefix.
    options+=(--skip-build)
  fi
  if [ "$mode" = test ] && [ "$package" = app ]; then
    runner=(bash "$ROOT/scripts/with-case-sensitive-apfs.sh" swift)
  fi
  "${runner[@]}" "$action" --package-path "$package" "${options[@]}"
  if [ "$(shasum -a 256 "$package/Package.resolved")" != "$before" ]; then
    echo "ci-native: $package/Package.resolved changed during a locked build" >&2
    return 1
  fi
  printf 'Swift %s %s took %s s (exact cache hit: %s)\n' "$package" "$mode" "$((SECONDS - start))" "$cache_hit"
}

if [ "$mode" = app-base ]; then
  log="$(mktemp)"
  trap 'rm -f -- "$log"' EXIT
  run_swift app false 2>&1 | tee "$log"
  # SwiftPM can exit successfully with no matching tests or a skipped test.
  if ! grep -Eq '^Test Case .*testOfficialArchiveInstallsSparse.* passed ' "$log"; then
    echo 'ci-native: the official archive App test did not run and pass' >&2
    exit 1
  fi
else
  run_swift app "${CCH_APP_CACHE_HIT:-false}"
  run_swift cli "${CCH_CLI_CACHE_HIT:-false}"
fi
