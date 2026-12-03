#!/usr/bin/env bash
# Builds the cchouse golden image: Debian 13 (trixie) ARM64 + X11/Openbox/Chromium + cch-guestd,
# static 10.98.0.2/24 (gw/DNS 10.98.0.1, no IPv6), VirtioFS /mnt/share. Output: base/debian13-arm64.{raw,efi} + manifest.json.
#
#   guest-image/build.sh [--out DIR] [--force]
#
# Env: CCH_GUESTD_DIR (default rust/target/linux/aarch64-unknown-linux-musl/release), CCHOUSE_HOME,
#      CCH_INCLUDE_HOST_SSH_KEY=1 and CCH_BAKE_CLAUDE=1 are opt-ins for local developer images.
# Inputs are pinned: one dated Debian cloud build (verified against the SHA-512 below, never `latest`)
# and one Claude Code release (installer gets the exact version; the result is checked, auto-update off).
# The builder VM gets a NAT NIC for provisioning; Claude Code normally installs on first guest use.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT=""; FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] && [ -n "$2" ] || { echo "--out needs a directory" >&2; exit 2; }; OUT="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
[ "$(uname -m)" = arm64 ] || { echo "needs Apple Silicon" >&2; exit 1; }
# Pinned inputs. Bump deliberately (and re-test the golden image) — never track `latest`.
DEBIAN_BUILD="20261130-2678"
DEBIAN_SHA512="0f2ed164c87601f9682a43fc286ba1e0687d959c61ebe17b225ce635936be8e15a348bd4647b26c2efd84c9ba75aced8e8bea92d960b218267dc4d665a125779"
CLAUDE_CODE_VERSION="2.1.334"
INCLUDE_HOST_KEYS="${CCH_INCLUDE_HOST_SSH_KEY:-0}"
BAKE_CLAUDE="${CCH_BAKE_CLAUDE:-0}"
case "$INCLUDE_HOST_KEYS:$BAKE_CLAUDE" in
  0:0|0:1|1:0|1:1) ;;
  *) echo "CCH_INCLUDE_HOST_SSH_KEY and CCH_BAKE_CLAUDE must be 0 or 1" >&2; exit 2 ;;
esac

# Data-root guard (same rules as cchouse.app): refuses old cchouse-cli / unmarked roots.
. "$HERE/scripts/data-root-guard.sh"

if [ -z "$OUT" ]; then
  DATA_ROOT="${CCHOUSE_HOME:-$HOME/Library/Application Support/cchouse}"
  guard_data_root "$DATA_ROOT"
  OUT="$DATA_ROOT/base"
fi
# Explicit --out included: never export into (or next to) old cchouse-cli data.
guard_out_dir "$OUT"; OUT="$OUT_ABS"
NAME=debian13-arm64
if [ -e "$OUT/$NAME.raw" ] && [ "$FORCE" != 1 ]; then
  echo "$OUT/$NAME.raw exists; pass --force to replace (existing accounts are independent clones and stay intact)" >&2; exit 1
fi

CACHE="$HERE/.cache"; WORK="$CACHE/work"
mkdir -p "$CACHE/dl" "$WORK"
GUESTD_DIR="${CCH_GUESTD_DIR:-$ROOT/rust/target/linux/aarch64-unknown-linux-musl/release}"
for b in cch-guestd cch-open-url; do
  [ -x "$GUESTD_DIR/$b" ] || { echo "missing $GUESTD_DIR/$b (build rust/cch-guestd for aarch64-unknown-linux-musl)" >&2; exit 1; }
  file "$GUESTD_DIR/$b" | grep -q 'ELF 64-bit.*ARM aarch64' || { echo "$b is not a Linux aarch64 ELF" >&2; exit 1; }
done
grep -aq 'display_scale' "$GUESTD_DIR/cch-guestd" ||
  { echo "cch-guestd lacks display_scale; rebuild the Linux aarch64 binaries" >&2; exit 1; }

echo "== builder tool"
(cd "$HERE/tool" && swift build -c release --arch arm64 2>&1 | tail -1)
TOOL="$(cd "$HERE/tool" && swift build -c release --arch arm64 --show-bin-path)/cchimg"
codesign --force --sign - --entitlements "$HERE/tool/cchimg.entitlements" "$TOOL"

echo "== Debian 13 cloud image $DEBIAN_BUILD (pinned)"
IMG="debian-13-generic-arm64-$DEBIAN_BUILD"
URL="https://cloud.debian.org/images/cloud/trixie/$DEBIAN_BUILD"
LINE="$DEBIAN_SHA512  $IMG.tar.xz"
cd "$CACHE/dl"
if ! { [ -f "$IMG.tar.xz" ] && echo "$LINE" | shasum -a 512 -c - >/dev/null 2>&1; }; then
  # Reuse an older undated download only if it is byte-identical to the pinned build.
  for old in debian-13-generic-arm64.tar.xz "$ROOT/.spike-cache/s2/dl/debian-13-generic-arm64.tar.xz"; do
    [ -f "$old" ] || continue
    if [ "$(shasum -a 512 "$old" | cut -d' ' -f1)" = "$DEBIAN_SHA512" ]; then
      cp -c "$old" "$IMG.tar.xz" 2>/dev/null || cp "$old" "$IMG.tar.xz"; break
    fi
  done
  if ! echo "$LINE" | shasum -a 512 -c - >/dev/null 2>&1; then
    curl -sSfL --proto '=https' -o "$IMG.tar.xz.part" "$URL/$IMG.tar.xz" && mv "$IMG.tar.xz.part" "$IMG.tar.xz"
  fi
fi
echo "$LINE" | shasum -a 512 -c -
IMG_SHA512="$DEBIAN_SHA512"

echo "== work disk"
rm -rf "$WORK" && mkdir -p "$WORK/x" "$WORK/seed/bin" "$WORK/seed/files"
tar -xJf "$CACHE/dl/$IMG.tar.xz" -C "$WORK/x"
mv "$WORK/x/disk.raw" "$WORK/disk.raw" && rmdir "$WORK/x"
truncate -s 12G "$WORK/disk.raw"   # sparse; cloud-init growpart expands the rootfs

echo "== seed"
cp "$GUESTD_DIR/cch-guestd" "$GUESTD_DIR/cch-open-url" "$WORK/seed/bin/"
cp "$HERE/files/"* "$WORK/seed/files/"
printf '%s\n' "$CLAUDE_CODE_VERSION" > "$WORK/seed/files/claude-code-version"
printf '%s\n' "$BAKE_CLAUDE" > "$WORK/seed/files/bake-claude"
if [ "$INCLUDE_HOST_KEYS" = 1 ]; then
  ( umask 077; for key in "$HOME"/.ssh/id_*.pub; do
    [ -f "$key" ] && [ ! -L "$key" ] || continue
    # Authorize public keys only, with no trailing identifying comments.
    awk '$1 ~ /^(ssh-|ecdsa-|sk-)/ && $2 ~ /^[A-Za-z0-9+\/=]+$/ && NF >= 2 { print $1, $2 }' "$key"
  done > "$WORK/seed/authorized_keys" )
fi
cat > "$WORK/seed/meta-data" <<EOM
instance-id: cch-golden-$(date +%s)
local-hostname: cch
EOM
cat > "$WORK/seed/user-data" <<'EOM'
#cloud-config
users:
  - name: claude
    gecos: Claude
    groups: [sudo, video, input, audio]
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
ssh_pwauth: false
disable_root: true
package_update: false
runcmd:
  - [bash, -c, "SEED=$(blkid -t TYPE=iso9660 -o device | head -n1); mkdir -p /mnt/s0 && mount -o ro $SEED /mnt/s0 && bash /mnt/s0/files/cch-provision.sh; rc=$?; umount /mnt/s0 2>/dev/null; exit $rc"]
power_state: {mode: poweroff, delay: now, condition: true}
EOM
rm -f "$WORK/seed.iso"
hdiutil makehybrid -quiet -o "$WORK/seed.iso" -iso -joliet -default-volume-name cidata "$WORK/seed"

echo "== provisioning (10–30 min)"
rm -f "$WORK/efi.nvram"
"$TOOL" provision --disk "$WORK/disk.raw" --efi "$WORK/efi.nvram" --seed "$WORK/seed.iso" \
  --serial-log "$WORK/serial.log" --timeout "${CCH_PROVISION_TIMEOUT:-2700}" | tee "$WORK/provision.log"
grep -q 'provision ok' "$WORK/provision.log" || { echo "provisioning failed; see $WORK/serial.log" >&2; exit 1; }
# Guest-controlled text: only ever passed as an argv value and validated by write-manifest.py.
CLAUDE_VER="$(grep -ao 'CCH-STEP claude-version .*' "$WORK/serial.log" | tail -n1 | sed 's/CCH-STEP claude-version //' | tr -d '\r')"
case "$BAKE_CLAUDE:$CLAUDE_VER" in
  "0:on_first_use" | "1:$CLAUDE_CODE_VERSION" | "1:$CLAUDE_CODE_VERSION (Claude Code)") ;;
  *) echo "Claude Code provisioning mode or version mismatch; image not exported" >&2; exit 1 ;;
esac

echo "== export → $OUT"
mkdir -p "$OUT"; chmod 700 "$OUT"
STAGE="$OUT/.staging"; rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -c "$WORK/disk.raw" "$STAGE/$NAME.raw" 2>/dev/null || cp "$WORK/disk.raw" "$STAGE/$NAME.raw"
cp "$WORK/efi.nvram" "$STAGE/$NAME.efi"
chmod 600 "$STAGE/$NAME.raw" "$STAGE/$NAME.efi"
RAW_SHA=$(shasum -a 256 "$STAGE/$NAME.raw" | cut -d' ' -f1)
EFI_SHA=$(shasum -a 256 "$STAGE/$NAME.efi" | cut -d' ' -f1)
GUESTD_SHA=$(shasum -a 256 "$GUESTD_DIR/cch-guestd" | cut -d' ' -f1)
python3 -I "$HERE/scripts/write-manifest.py" "$STAGE/manifest.json" "$NAME" "$IMG.tar.xz" "$IMG_SHA512" \
  "$RAW_SHA" "$(stat -f %z "$STAGE/$NAME.raw")" "$EFI_SHA" "$GUESTD_SHA" "$CLAUDE_VER" "$CLAUDE_CODE_VERSION" "$INCLUDE_HOST_KEYS" \
  || { echo "manifest rejected (see above); image not exported" >&2; rm -rf "$STAGE"; exit 1; }
# Provisioning installs the display-scale helper and the host-cache-aware Claude launcher.
python3 -I - "$STAGE/manifest.json" <<'PY' || { echo "manifest capability update failed; image not exported" >&2; rm -rf "$STAGE"; exit 1; }
import json
import sys

with open(sys.argv[1], "r+", encoding="utf-8") as manifest_file:
    manifest = json.load(manifest_file)
    capabilities = manifest["capabilities"]
    for capability in ("display_scale", "claude_cache"):
        if capability not in capabilities:
            capabilities.append(capability)
    manifest_file.seek(0)
    json.dump(manifest, manifest_file, indent=2)
    manifest_file.write("\n")
    manifest_file.truncate()
PY
for f in "$NAME.raw" "$NAME.efi" manifest.json; do mv -f "$STAGE/$f" "$OUT/$f"; done
rmdir "$STAGE"
rm -f "$WORK/disk.raw"
echo "done: $OUT"; cat "$OUT/manifest.json"
