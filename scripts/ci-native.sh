#!/usr/bin/env bash
# Shared locked native build for push tests and the latest-Xcode release compile.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
mode="${1:-}"
if [ "${CCH_CI_NATIVE_MODE:-}" = "mac-shell-only" ] && { [ -z "$mode" ] || [ "$mode" = "test" ] || [ "$mode" = "all" ]; }; then
  mode="--mac-shell-only"
fi
case "$mode" in
  test|build|swift|all|--mac-shell-only) ;;
  *) echo 'usage: ci-native.sh test|build|swift|all|--mac-shell-only' >&2; exit 2 ;;
esac
if [ "$mode" = "all" ]; then
  mode="test"
  export CCH_CI_MAC_SHELL="${CCH_CI_MAC_SHELL:-1}"
fi
if [ "$(uname -m)" != arm64 ]; then
  echo 'ci-native: an Apple Silicon arm64 runner is required' >&2
  exit 1
fi

mac_shell_clean_env=(
  env
  -u CARGO_ENCODED_RUSTFLAGS
  -u CARGO_TERM_COLOR
  -u CARGO_PROFILE_RELEASE_STRIP
  -u CCH_NETHELPER
  -u CCH_CI_MAC_SHELL
  -u CCH_CI_NATIVE_MODE
  -u CCH_SWIFT_PARALLEL
  -u CCH_SWIFT_PARALLEL_WORKERS
  -u CCH_APP_CACHE_HIT
  -u CCH_CLI_CACHE_HIT
  -u RUSTFLAGS
  "CCH_HOSTILE=${CCH_HOSTILE:-1}"
)

if [ "$mode" = "--mac-shell-only" ]; then
  exec "${mac_shell_clean_env[@]}" python3 -I "$ROOT/scripts/run-shell-tests.py" --lane macos
fi

unset RUSTFLAGS
export CARGO_TERM_COLOR=never MACOSX_DEPLOYMENT_TARGET=14.0
path_flags=("--remap-path-prefix=$HOME=/build" "--remap-path-prefix=$ROOT=/src"
            "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry=/deps")
CARGO_ENCODED_RUSTFLAGS="$(printf '%s\037%s\037%s\037%s' '-Dwarnings' "${path_flags[@]}")"
export CARGO_ENCODED_RUSTFLAGS
# Match the release builder: stripping host proc-macro dylibs can make dyld reject
# their LINKEDIT layout on newer macOS, before the actual workspace build runs.
export CARGO_PROFILE_RELEASE_STRIP=none
export CCH_NETHELPER="$ROOT/rust/target/release/cch-nethelper"

if [ "$mode" = swift ]; then
  # Keep the host dependency features from the full workspace build, including guestd's tokio/process.
  cargo build --manifest-path rust/Cargo.toml --workspace --exclude cch-guestd --features tokio/process --locked --release
else
  rustup component add clippy
  rustup target add aarch64-unknown-linux-musl
  cargo build --manifest-path rust/Cargo.toml --workspace --locked --release
  if [ "$mode" = test ]; then
    cargo clippy --manifest-path rust/Cargo.toml --workspace --locked --all-targets -- -D warnings
    # cch-guestd is tested under real delegated Linux cgroups in guestd-linux.
    cargo test --manifest-path rust/Cargo.toml --workspace --exclude cch-guestd --locked --release
  fi

  (
    export CCH_GUESTD_BUILD="$(git rev-parse --verify HEAD)"
    CARGO_ENCODED_RUSTFLAGS="$(printf '%s\037%s\037%s\037%s\037%s' '-Dwarnings' '-Clinker=rust-lld' \
      "${path_flags[@]}")"
    export CARGO_ENCODED_RUSTFLAGS
    guest_target=(--manifest-path rust/Cargo.toml --locked -p cch-guestd
                  --target aarch64-unknown-linux-musl --target-dir rust/target/linux)
    cargo build "${guest_target[@]}" --release --bins
  )
fi

swift_common_options=(--force-resolved-versions --disable-index-store
                      -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings)

verify_resolved_unchanged() {
  local package="$1" before="$2" after
  after="$(shasum -a 256 "$package/Package.resolved")" || return $?
  if [ "$after" != "$before" ]; then
    echo "ci-native: $package/Package.resolved changed during a locked build" >&2
    return 1
  fi
}

run_swift_build_tests() {
  local package="$1" cache_hit="$2" before start="$SECONDS"
  if [ "$cache_hit" = true ]; then
    return 0
  fi
  before="$(shasum -a 256 "$package/Package.resolved")" || return $?
  swift build --build-tests --package-path "$package" "${swift_common_options[@]}" || return $?
  verify_resolved_unchanged "$package" "$before" || return $?
  printf 'Swift %s build-tests took %s s\n' "$package" "$((SECONDS - start))"
}

run_swift() {
  local package="$1" cache_hit="$2" action="$3" force_skip_build="${4:-false}" before start="$SECONDS" status=0
  local options=("${swift_common_options[@]}")
  local runner=(swift)
  before="$(shasum -a 256 "$package/Package.resolved")" || return $?
  if [ "$action" = build ]; then
    options+=(--configuration release)
  elif [ "$cache_hit" = true ] || [ "$force_skip_build" = true ]; then
    # Exact cache hits and pre-built test bundles skip recompilation during test execution.
    options+=(--skip-build)
  fi
  if [ "$action" = test ] && [ "${CCH_SWIFT_PARALLEL:-0}" = "1" ]; then
    local workers="${CCH_SWIFT_PARALLEL_WORKERS:-2}"
    case "$workers" in
      ''|*[!0-9]*|0*)
        echo "ci-native: invalid CCH_SWIFT_PARALLEL_WORKERS: $workers" >&2
        return 2
        ;;
    esac
    options+=(--parallel --num-workers "$workers")
  fi
  if [ "$action" = test ] && [ "$package" = app ]; then
    runner=(bash "$ROOT/scripts/with-case-sensitive-apfs.sh" swift)
  fi
  "${runner[@]}" "$action" --package-path "$package" "${options[@]}" || status=$?
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  verify_resolved_unchanged "$package" "$before" || return $?
  printf 'Swift %s %s took %s s (exact cache hit: %s)\n' "$package" "$action" "$((SECONDS - start))" "$cache_hit"
}

if [ "$mode" = build ]; then
  run_swift app "${CCH_APP_CACHE_HIT:-false}" build
  run_swift cli "${CCH_CLI_CACHE_HIT:-false}" build
elif [ "${CCH_CI_MAC_SHELL:-0}" = "1" ]; then
  # Compile Swift test targets first so compilation is not starved by background shell tests.
  run_swift_build_tests app "${CCH_APP_CACHE_HIT:-false}"
  run_swift_build_tests cli "${CCH_CLI_CACHE_HIT:-false}"

  mac_shell_pid=""
  mac_shell_log="$(mktemp "${TMPDIR:-/tmp}/cch-ci-mac-shell.XXXXXX")"
  mac_shell_log_flushed=0
  mac_shell_start="$SECONDS"
  cleanup_mac_shell() {
    if [ -n "$mac_shell_pid" ]; then
      kill -TERM -- "-$mac_shell_pid" 2>/dev/null || kill -TERM "$mac_shell_pid" 2>/dev/null || true
      local attempt=0
      while [ "$attempt" -lt 50 ]; do
        if ! kill -0 -- "-$mac_shell_pid" 2>/dev/null && ! kill -0 "$mac_shell_pid" 2>/dev/null; then
          break
        fi
        sleep 0.1
        attempt=$((attempt + 1))
      done
      if kill -0 -- "-$mac_shell_pid" 2>/dev/null || kill -0 "$mac_shell_pid" 2>/dev/null; then
        kill -KILL -- "-$mac_shell_pid" 2>/dev/null || kill -KILL "$mac_shell_pid" 2>/dev/null || true
      fi
      wait "$mac_shell_pid" 2>/dev/null || true
      mac_shell_pid=""
    fi
    if [ "$mac_shell_log_flushed" -eq 0 ] && [ -n "$mac_shell_log" ] && [ -s "$mac_shell_log" ]; then
      printf '=== macOS shell tests (lane: macos, interrupted after %s s) ===\n' "$((SECONDS - mac_shell_start))"
      cat "$mac_shell_log"
      mac_shell_log_flushed=1
    fi
    if [ -n "$mac_shell_log" ]; then
      rm -f -- "$mac_shell_log"
      mac_shell_log=""
    fi
  }
  trap cleanup_mac_shell EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # Launch directly (no wrapper subshell) in its own process group with stdin detached.
  set -m
  "${mac_shell_clean_env[@]}" nice -n 10 python3 -I "$ROOT/scripts/run-shell-tests.py" --lane macos </dev/null >"$mac_shell_log" 2>&1 &
  mac_shell_pid=$!
  set +m

  swift_status=0
  run_swift app "${CCH_APP_CACHE_HIT:-false}" test true || swift_status=$?
  if [ "$swift_status" -eq 0 ]; then
    run_swift cli "${CCH_CLI_CACHE_HIT:-false}" test true || swift_status=$?
  fi

  mac_shell_status=0
  wait "$mac_shell_pid" || mac_shell_status=$?
  mac_shell_pid=""
  printf '=== macOS shell tests (lane: macos, %s s, exit %s) ===\n' "$((SECONDS - mac_shell_start))" "$mac_shell_status"
  cat "$mac_shell_log"
  mac_shell_log_flushed=1
  rm -f -- "$mac_shell_log"
  mac_shell_log=""

  if [ "$swift_status" -ne 0 ]; then
    exit "$swift_status"
  fi
  if [ "$mac_shell_status" -ne 0 ]; then
    echo "ci-native: macOS shell tests failed (exit $mac_shell_status)" >&2
    exit "$mac_shell_status"
  fi
else
  run_swift app "${CCH_APP_CACHE_HIT:-false}" test
  run_swift cli "${CCH_CLI_CACHE_HIT:-false}" test
fi
