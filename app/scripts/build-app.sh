#!/usr/bin/env bash
# Builds build/cchouse.app (release, arm64): links the official Rust gateway, embeds Sparkle.framework
# (non-sandboxed layout without XPCServices), bundles the cch CLI, cch-nethelper and a pinned,
# SHA-256-verified Xray into Contents/Resources/bin, puts the guest ELF binaries in
# Contents/Resources/guest, signs inside-out with com.apple.security.virtualization and verifies.
# Every missing or mismatched input is a hard error.
#   Gateway lib + nethelper: $CCH_GATEWAY_LIB_DIR, default ../rust/target/release (cargo build --release in rust/).
#   Xray: downloaded once into app/.cache/xray/ (or CCH_XRAY_ZIP=/path/to/the/pinned.zip), checked against XRAY_SHA256.
# --dev (scripts/dev-run.sh): a debug build (CCH_DEV_CONFIGURATION=release for release) at build/cchouse-dev.app,
# bundle id com.cchouse.app.dev, signed with a stable local identity so rebuilds keep their macOS privacy grants.
# No strip and no test-hook check (a debug build keeps both); never published.
#   Identity: $CCH_DEV_CODESIGN_IDENTITY, else a keychain "cchouse Local Dev" or "Apple Development" one, else ad hoc.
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
elif [ "${1:-}" = --dev ]; then
  [ "$#" -eq 1 ] || die 'usage: build-app.sh [--release|--dev]'
  dev_configuration="${CCH_DEV_CONFIGURATION:-debug}"
  case "$dev_configuration" in debug|release) ;; *) die 'CCH_DEV_CONFIGURATION must be debug or release' ;; esac
  swift_build=(swift build -c "$dev_configuration" --arch arm64)
elif [ "$#" -ne 0 ]; then
  die 'usage: build-app.sh [--release|--dev]'
fi
for guest_bin in "${guest_bins[@]}"; do
  artifact="$GUEST_DIR/$guest_bin"
  [ -f "$artifact" ] && [ ! -L "$artifact" ] && [ -x "$artifact" ] || die "missing guest executable: $artifact (run scripts/ci-native.sh build)"
  kind="$(LC_ALL=C /usr/bin/file -b "$artifact")"
  [[ "$kind" = 'ELF 64-bit'*'ARM aarch64'* && "$kind" = *'statically linked'* ]] || die "expected static ARM64 ELF: $artifact"
done
cmp -s "$CRATE_HDR" "$APP_DIR/Sources/CCHGatewayC/include/cch_gateway.h" \
  || die "Sources/CCHGatewayC/include/cch_gateway.h differs from rust/cch-gateway/include/cch_gateway.h — re-vendor it"

# Pinned Xray: verify the archive hash before caching or extracting.
CACHE="$APP_DIR/.cache/xray/$XRAY_VERSION"
mkdir -p "$CACHE"
ZIP="${CCH_XRAY_ZIP:-$CACHE/$XRAY_ASSET}"
[ ! -L "$ZIP" ] || die "unexpected xray archive path: $ZIP"
if [ ! -f "$ZIP" ]; then
  echo "downloading $XRAY_URL"
  mkdir -p "$(dirname "$ZIP")"
  part="$(mktemp "$(dirname "$ZIP")/.${XRAY_ASSET}.XXXXXX")"
  if ! curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 2 -o "$part" "$XRAY_URL"; then
    rm -f -- "$part"
    die "xray download failed"
  fi
  got="$(shasum -a 256 "$part" | awk '{print $1}')"
  if [ "$got" != "$XRAY_SHA256" ]; then
    rm -f -- "$part"
    die "xray archive SHA-256 mismatch: got $got, want $XRAY_SHA256 ($XRAY_URL)"
  fi
  mv -f "$part" "$ZIP"
fi
[ -f "$ZIP" ] && [ ! -L "$ZIP" ] || die "unexpected xray archive path: $ZIP"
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
if [ "${1:-}" = --dev ]; then OUT="$APP_DIR/build/cchouse-dev.app"; fi
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Frameworks" "$OUT/Contents/Resources/bin" "$OUT/Contents/Resources/guest"
cp "$BIN/cchouse" "$OUT/Contents/MacOS/cchouse"
if codesign --display "$OUT/Contents/MacOS/cchouse" >/dev/null 2>&1; then
  codesign --remove-signature "$OUT/Contents/MacOS/cchouse"
fi
sdk_ver="$(xcrun --show-sdk-version)"
xcrun vtool -set-build-version macos 14.0 "$sdk_ver" -replace -output "$OUT/Contents/MacOS/cchouse" "$OUT/Contents/MacOS/cchouse"
otool -l "$OUT/Contents/MacOS/cchouse" | awk '/cmd LC_BUILD_VERSION/,/ntools/' | grep -q "sdk $sdk_ver" \
  || die "binary SDK stamp mismatch (expected sdk $sdk_ver)"
has_frameworks_rpath() {
  otool -l "$1" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
    in_rpath && $1 == "path" { if ($2 == "@executable_path/../Frameworks") found = 1; in_rpath = 0 }
    END { exit(found ? 0 : 1) }
  '
}
if ! has_frameworks_rpath "$OUT/Contents/MacOS/cchouse"; then
  install_name_tool -add_rpath @executable_path/../Frameworks "$OUT/Contents/MacOS/cchouse"
fi
cp "$APP_DIR/Resources/Info.plist" "$OUT/Contents/Info.plist"
if [ "${1:-}" = --release ] && [ -n "${CCH_RELEASE_VERSION:-}" ]; then
  /usr/bin/plutil -replace CFBundleShortVersionString -string "$CCH_RELEASE_VERSION" "$OUT/Contents/Info.plist"
fi
if [ "${1:-}" = --dev ]; then
  dev_version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$OUT/Contents/Info.plist")-dev"
  /usr/bin/plutil -replace CFBundleIdentifier -string com.cchouse.app.dev "$OUT/Contents/Info.plist"
  /usr/bin/plutil -replace CFBundleName -string 'cchouse Dev' "$OUT/Contents/Info.plist"
  /usr/bin/plutil -replace CFBundleDisplayName -string 'cchouse Dev' "$OUT/Contents/Info.plist"
  /usr/bin/plutil -replace CFBundleShortVersionString -string "$dev_version" "$OUT/Contents/Info.plist"
  /usr/bin/plutil -replace CCHDevBuild -bool true "$OUT/Contents/Info.plist"
fi
/usr/bin/plutil -replace CCHGitCommit -string "$git_commit" "$OUT/Contents/Info.plist"
/usr/bin/plutil -replace CCHXrayVersion -string "$XRAY_VERSION" "$OUT/Contents/Info.plist"
/usr/bin/plutil -replace CCHXraySHA256 -string "$XRAY_SHA256" "$OUT/Contents/Info.plist"
cp "$APP_DIR/Resources/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
for resource in runtime-manifest.json Packages.gz legacy-runtime.json; do
  [ -f "$APP_DIR/Resources/$resource" ] || die "missing runtime resource: $resource"
  install -m 0644 "$APP_DIR/Resources/$resource" "$OUT/Contents/Resources/$resource"
done
cp -R "$ROOT/guest-image/files" "$OUT/Contents/Resources/guest-files"
install -m 0755 "$ROOT/guest-image/cchbin/cch-upgrade" "$OUT/Contents/Resources/cch-upgrade"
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
# guest-image/cchbin/ reaches every disk through /mnt/cchbin only; it is not part of the disk recipe.
guest_scripts=(files/cch-ime-bridge files/cch-ime-session cchbin/cch-set-color-scheme)
for guest_path in "${guest_scripts[@]}"; do
  guest_script="${guest_path##*/}"
  script_src="$ROOT/guest-image/$guest_path"
  [ -f "$script_src" ] && [ ! -L "$script_src" ] || die "missing guest script: $script_src"
  guest_out="$OUT/Contents/Resources/guest/$guest_script"
  install -m 0755 "$script_src" "$guest_out"
  checksum="$(shasum -a 256 "$guest_out" | awk '{print $1}')"
  /usr/bin/plutil -insert "CCHGuestBinChecksums.$guest_script" -string "$checksum" "$plist"
done
/usr/bin/plutil -lint "$plist"
# SwiftPM resource bundles (SwiftTerm) live next to the binary.
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$OUT/Contents/Resources/"; done

# Embed Sparkle.framework (non-sandboxed app: drop unused XPCServices before signing).
sparkle_src="$BIN/Sparkle.framework"
[ -d "$sparkle_src" ] || die "missing $sparkle_src"
sparkle_dst="$OUT/Contents/Frameworks/Sparkle.framework"
ditto "$sparkle_src" "$sparkle_dst"
rm -rf "$sparkle_dst/Versions/B/XPCServices" "$sparkle_dst/XPCServices"
[ -f "$sparkle_dst/Versions/B/Autoupdate" ] && [ -d "$sparkle_dst/Versions/B/Updater.app" ] && [ -f "$sparkle_dst/Versions/B/Sparkle" ] \
  || die "incomplete Sparkle.framework in $sparkle_dst"

[ -d "$ROOT/cli" ] || die "missing $ROOT/cli"
(cd "$ROOT/cli" && "${swift_build[@]}")
cp "$(cd "$ROOT/cli" && "${swift_build[@]}" --show-bin-path)/cch" "$OUT/Contents/Resources/bin/cch"
cp "$LIB_DIR/cch-nethelper" "$OUT/Contents/Resources/bin/cch-nethelper"
cp "$XRAY_DIR/xray" "$OUT/Contents/Resources/bin/xray"

sign_identity=-
if [ "${1:-}" = --dev ]; then
  # A stable certificate keeps the designated requirement (and so TCC grants) across rebuilds; ad hoc does not.
  # Only valid identities, by SHA-1: an expired or untrusted certificate with the same name never wins.
  valid="$( { security find-identity -v -p codesigning 2>/dev/null || true; } )"
  pick() { printf '%s\n' "$valid" | awk -v name="$1" 'index($0, name) && $2 ~ /^[0-9A-F]{40}$/ {print $2; exit}'; }
  sign_identity="${CCH_DEV_CODESIGN_IDENTITY:-}"
  [ -n "$sign_identity" ] || sign_identity="$(pick '"cchouse Local Dev"')"
  [ -n "$sign_identity" ] || sign_identity="$(pick '"Apple Development: ')"
  if [ -z "$sign_identity" ]; then
    sign_identity=-
    echo 'build-app: no stable dev signing identity; signing ad hoc, so macOS asks for folder/clipboard/network access again after each rebuild.' >&2
    echo 'build-app: fix once: Keychain Access > Certificate Assistant > Create a Certificate, name "cchouse Local Dev", type Code Signing, then set it to Always Trust for code signing (or set CCH_DEV_CODESIGN_IDENTITY).' >&2
  fi
else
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
fi
sign_args=(--force --sign "$sign_identity")
if [ "$sign_identity" != - ]; then
  # Hardened Runtime enables Library Validation, which rejects embedded Sparkle.framework unless the
  # signing identity is an Apple-issued certificate with a real TeamIdentifier (ad-hoc and local
  # self-signed certificates like "cchouse Local Dev" have TeamIdentifier=not set).
  probe_bin="$OUT/Contents/Resources/bin/cch"
  codesign "${sign_args[@]}" "$probe_bin"
  team_id="$(codesign -dv "$probe_bin" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
  if [ -n "$team_id" ] && [ "$team_id" != "not set" ] && \
     codesign --verify -R='anchor apple generic' "$probe_bin" >/dev/null 2>&1; then
    sign_args+=(--options runtime)
  fi
fi
for f in "$OUT/Contents/Resources/bin/"*; do
  codesign "${sign_args[@]}" "$f"
done
codesign "${sign_args[@]}" "$sparkle_dst/Versions/B/Autoupdate"
codesign "${sign_args[@]}" "$sparkle_dst/Versions/B/Updater.app"
codesign "${sign_args[@]}" "$sparkle_dst"
codesign "${sign_args[@]}" --entitlements "$APP_DIR/Resources/cchouse.entitlements" "$OUT"
codesign --verify --deep --strict --verbose=2 "$OUT"
has_frameworks_rpath "$OUT/Contents/MacOS/cchouse" \
  || die "cchouse executable missing @executable_path/../Frameworks rpath"
sparkle_dep="$(otool -L "$OUT/Contents/MacOS/cchouse" | awk '/@rpath\/Sparkle\.framework\// {print $1; exit}')"
[ -n "$sparkle_dep" ] || die "cchouse executable does not link @rpath/Sparkle.framework"
[ -f "$OUT/Contents/Frameworks/${sparkle_dep#@rpath/}" ] \
  || die "unresolvable Sparkle dependency: $sparkle_dep"
[ ! -e "$sparkle_dst/XPCServices" ] && [ ! -L "$sparkle_dst/XPCServices" ] && [ ! -e "$sparkle_dst/Versions/B/XPCServices" ] \
  || die "unexpected Sparkle XPCServices in bundle"
codesign -d --entitlements - "$OUT" 2>/dev/null | grep -q com.apple.security.virtualization \
  || die "virtualization entitlement missing"
for h in cch cch-nethelper xray; do [ -x "$OUT/Contents/Resources/bin/$h" ] || die "bundle missing bin/$h"; done
"$OUT/Contents/Resources/bin/xray" version | head -1 | grep -q "${XRAY_VERSION#v}" || die "bundled xray is not $XRAY_VERSION"
echo "built $OUT (gateway: $LIB_DIR, xray $XRAY_VERSION)"
