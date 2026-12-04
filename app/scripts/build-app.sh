#!/usr/bin/env bash
# Builds build/cchouse.app (release, arm64): links the official Rust gateway, bundles the cch CLI,
# cch-nethelper and a pinned, SHA-256-verified Xray into Contents/Resources/bin, puts the guest ELF
# binaries in Contents/Resources/guest, ad-hoc signs with
# com.apple.security.virtualization and verifies. Every missing or mismatched input is a hard error.
#   Gateway lib + nethelper: $CCH_GATEWAY_LIB_DIR, default ../rust/target/release (cargo build --release in rust/).
#   Xray: downloaded once into app/.cache/xray/ (or CCH_XRAY_ZIP=/path/to/the/pinned.zip), checked against XRAY_SHA256.
set -euo pipefail
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$APP_DIR/.." && pwd)"
LIB_DIR="${CCH_GATEWAY_LIB_DIR:-$ROOT/rust/target/release}"
case "$LIB_DIR" in /*) ;; *) LIB_DIR="$APP_DIR/$LIB_DIR" ;; esac
GUEST_DIR="${CCH_GUESTD_DIR:-$ROOT/rust/target/linux/aarch64-unknown-linux-musl/release}"
case "$GUEST_DIR" in /*) ;; *) GUEST_DIR="$APP_DIR/$GUEST_DIR" ;; esac
guest_bins=(cch-guestd cch-open-url)

XRAY_VERSION="v26.11.9"
XRAY_ASSET="Xray-macos-arm64-v8a.zip"
XRAY_SHA256="233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26"
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$XRAY_ASSET"

die() { echo "build-app: $*" >&2; exit 1; }

[ -f "$LIB_DIR/libcch_gateway.a" ] || die "missing $LIB_DIR/libcch_gateway.a (run cargo build --release in rust/)"
[ -x "$LIB_DIR/cch-nethelper" ] || die "missing $LIB_DIR/cch-nethelper (run cargo build --release in rust/)"
CRATE_HDR="$ROOT/rust/cch-gateway/include/cch_gateway.h"
[ -f "$CRATE_HDR" ] || die "missing $CRATE_HDR"
swift_build=(swift build -c release --arch arm64)
if [ "${1:-}" = --release ]; then
  swift_build+=(--force-resolved-versions -Xswiftc -warnings-as-errors -Xlinker -fatal_warnings)
  if [ -n "${CCH_RELEASE_VERSION:-}" ]; then
    [[ "$CCH_RELEASE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] ||
      die 'invalid release version override'
  fi
  [ "$#" -eq 1 ] || die 'usage: build-app.sh [--release]'
  [ -n "${CCH_GATEWAY_LIB_DIR:-}" ] || die 'release build requires an explicit Rust artifact directory'
  marker="${CCH_RELEASE_BUILD_MARKER:-}"
  [ -f "$marker" ] || die 'release build requires the Rust build start marker'
  for artifact in "$LIB_DIR/libcch_gateway.a" "$LIB_DIR/cch-nethelper"; do
    [ ! -L "$artifact" ] && [ "$artifact" -nt "$marker" ] || die "stale Rust release artifact: $artifact"
  done
  [ -n "${CCH_GUESTD_DIR:-}" ] || die 'release build requires an explicit musl guest artifact directory'
  for guest_bin in "${guest_bins[@]}"; do
    artifact="$GUEST_DIR/$guest_bin"
    [ ! -L "$artifact" ] && [ "$artifact" -nt "$marker" ] || die "stale Rust release artifact: $artifact"
  done
elif [ "$#" -ne 0 ]; then
  die 'usage: build-app.sh [--release]'
fi
for guest_bin in "${guest_bins[@]}"; do
  artifact="$GUEST_DIR/$guest_bin"
  [ -f "$artifact" ] && [ ! -L "$artifact" ] && [ -x "$artifact" ] || die "missing guest executable: $artifact (run scripts/ci-native.sh build)"
  kind="$(LC_ALL=C /usr/bin/file -b "$artifact")"
  [[ "$kind" = 'ELF 64-bit'*'ARM aarch64'* && "$kind" = *'statically linked'* ]] || die "expected static ARM64 ELF: $artifact"
done
cmp -s "$CRATE_HDR" "$APP_DIR/Sources/CCHGatewayC/include/cch_gateway.h" \
  || die "Sources/CCHGatewayC/include/cch_gateway.h differs from rust/cch-gateway/include/cch_gateway.h — re-vendor it"

# Pinned Xray: verify the archive hash before anything is extracted.
CACHE="$APP_DIR/.cache/xray/$XRAY_VERSION"
mkdir -p "$CACHE"
ZIP="${CCH_XRAY_ZIP:-$CACHE/$XRAY_ASSET}"
if [ ! -f "$ZIP" ]; then
  echo "downloading $XRAY_URL"
  curl -fL --proto '=https' --tlsv1.2 --retry 2 -o "$ZIP.part" "$XRAY_URL" || { rm -f "$ZIP.part"; die "xray download failed"; }
  mv "$ZIP.part" "$ZIP"
fi
got="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
[ "$got" = "$XRAY_SHA256" ] || die "xray archive SHA-256 mismatch: got $got, want $XRAY_SHA256 ($ZIP)"
XRAY_DIR="$(mktemp -d)"
trap 'rm -rf "$XRAY_DIR"' EXIT
unzip -q -o "$ZIP" xray -d "$XRAY_DIR" || die "xray binary not found in $ZIP"
[ -f "$XRAY_DIR/xray" ] && [ ! -L "$XRAY_DIR/xray" ] || die "unexpected xray entry in $ZIP"
chmod 0755 "$XRAY_DIR/xray"

export CCH_GATEWAY_LIB_DIR="$LIB_DIR"
git_commit="$(git -C "$ROOT" rev-parse --verify HEAD)"
cd "$APP_DIR"
"${swift_build[@]}"
BIN="$("${swift_build[@]}" --show-bin-path)"

OUT="$APP_DIR/build/cchouse.app"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources/bin" "$OUT/Contents/Resources/guest"
cp "$BIN/cchouse" "$OUT/Contents/MacOS/cchouse"
cp "$APP_DIR/Resources/Info.plist" "$OUT/Contents/Info.plist"
if [ "${1:-}" = --release ] && [ -n "${CCH_RELEASE_VERSION:-}" ]; then
  /usr/bin/plutil -replace CFBundleShortVersionString -string "$CCH_RELEASE_VERSION" "$OUT/Contents/Info.plist"
fi
/usr/bin/plutil -replace CCHGitCommit -string "$git_commit" "$OUT/Contents/Info.plist"
/usr/bin/plutil -replace CCHXrayVersion -string "$XRAY_VERSION" "$OUT/Contents/Info.plist"
/usr/bin/plutil -replace CCHXraySHA256 -string "$XRAY_SHA256" "$OUT/Contents/Info.plist"
cp "$APP_DIR/Resources/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
for resource in runtime-manifest.json Packages.gz; do
  [ -f "$APP_DIR/Resources/$resource" ] || die "missing runtime resource: $resource"
  install -m 0644 "$APP_DIR/Resources/$resource" "$OUT/Contents/Resources/$resource"
done
cp -R "$ROOT/guest-image/files" "$OUT/Contents/Resources/guest-files"
guest_commit="$(python3 -I -c '
from pathlib import Path
import sys
path, commit = sys.argv[1:]
print(commit if commit.encode() in Path(path).read_bytes() else "")
' "$GUEST_DIR/cch-guestd" "$git_commit")"
if [ "${1:-}" = --release ] && [ "$guest_commit" != "$git_commit" ]; then
  die 'guestd was not compiled with the release commit'
fi
/usr/bin/plutil -replace CCHGuestdCommit -string "${guest_commit:-dev}" "$OUT/Contents/Info.plist"
plist="$OUT/Contents/Info.plist"
/usr/bin/plutil -replace CCHGuestBinChecksums -xml '<dict/>' "$plist"
for guest_bin in "${guest_bins[@]}"; do
  guest_out="$OUT/Contents/Resources/guest/$guest_bin"
  install -m 0755 "$GUEST_DIR/$guest_bin" "$guest_out"
  checksum="$(shasum -a 256 "$guest_out" | awk '{print $1}')"
  /usr/bin/plutil -insert "CCHGuestBinChecksums.$guest_bin" -string "$checksum" "$plist"
done
guest_scripts=(cch-ime-bridge cch-ime-session)
for guest_script in "${guest_scripts[@]}"; do
  script_src="$ROOT/guest-image/files/$guest_script"
  [ -f "$script_src" ] && [ ! -L "$script_src" ] || die "missing guest script: $script_src"
  guest_out="$OUT/Contents/Resources/guest/$guest_script"
  install -m 0755 "$script_src" "$guest_out"
  checksum="$(shasum -a 256 "$guest_out" | awk '{print $1}')"
  /usr/bin/plutil -insert "CCHGuestBinChecksums.$guest_script" -string "$checksum" "$plist"
done
/usr/bin/plutil -lint "$plist"
# SwiftPM resource bundles (SwiftTerm) live next to the binary.
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$OUT/Contents/Resources/"; done

[ -d "$ROOT/cli" ] || die "missing $ROOT/cli"
(cd "$ROOT/cli" && "${swift_build[@]}")
cp "$(cd "$ROOT/cli" && "${swift_build[@]}" --show-bin-path)/cch" "$OUT/Contents/Resources/bin/cch"
cp "$LIB_DIR/cch-nethelper" "$OUT/Contents/Resources/bin/cch-nethelper"
cp "$XRAY_DIR/xray" "$OUT/Contents/Resources/bin/xray"

# Swift and Rust linkers can leave the build machine's absolute paths in their symbol/debug maps.
# Strip the generated copies before signing so the finished bundle passes the artifact privacy gate.
for f in "$OUT/Contents/MacOS/cchouse" "$OUT/Contents/Resources/bin/cch" "$OUT/Contents/Resources/bin/cch-nethelper"; do
  if codesign --display "$f" >/dev/null 2>&1; then codesign --remove-signature "$f"; fi
  if [ "$f" = "$OUT/Contents/MacOS/cchouse" ]; then
    # Keep local Swift symbols so the test-hook check can inspect the shipped executable.
    /usr/bin/strip -S "$f"
  else
    /usr/bin/strip -S -x "$f"
  fi
done
bash "$ROOT/scripts/check-release-test-hooks.sh" "$OUT/Contents/MacOS/cchouse"
for f in "$OUT/Contents/Resources/bin/"*; do
  codesign --force --sign - --options runtime "$f"
done
codesign --force --sign - --options runtime --entitlements "$APP_DIR/Resources/cchouse.entitlements" "$OUT"
codesign --verify --strict --verbose=2 "$OUT"
codesign -d --entitlements - "$OUT" 2>/dev/null | grep -q com.apple.security.virtualization \
  || die "virtualization entitlement missing"
for h in cch cch-nethelper xray; do [ -x "$OUT/Contents/Resources/bin/$h" ] || die "bundle missing bin/$h"; done
"$OUT/Contents/Resources/bin/xray" version | head -1 | grep -q "${XRAY_VERSION#v}" || die "bundled xray is not $XRAY_VERSION"
echo "built $OUT (gateway: $LIB_DIR, xray $XRAY_VERSION)"
