#!/usr/bin/env bash
# Build the NoCloud seed for the isolated Phase 0 resolver or offline provisioner.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
mode="${1:-}"
out="${2:-}"
case "$mode:$#" in
  resolve:4|offline:3) ;;
  *)
    echo "usage: $0 resolve OUTPUT.iso IMAGE_SIZE SNAPSHOT | offline OUTPUT.iso GUEST_BIN_DIR" >&2
    exit 2
    ;;
esac
[ ! -e "$out" ] || { echo "seed destination already exists" >&2; exit 2; }
seed=$(mktemp -d "$(dirname "$out")/.cch-seed.XXXXXX")
trap 'rm -rf "$seed"' EXIT
cat > "$seed/meta-data" <<'EOF'
instance-id: cch-phase0
local-hostname: cch
EOF
cat > "$seed/user-data" <<'EOF'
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
EOF

if [ "$mode" = offline ]; then
  mkdir "$seed/bin" "$seed/files"
  cp "$HERE/files/"* "$seed/files/"
  cp "$3/cch-guestd" "$3/cch-open-url" "$seed/bin/"
  sed -n 's/^CLAUDE_CODE_VERSION="\([0-9.]*\)"$/\1/p' "$HERE/build.sh" > "$seed/files/claude-code-version"
  [ -s "$seed/files/claude-code-version" ]
  printf '0\n' > "$seed/files/bake-claude"
  touch "$seed/files/offline-provision"
  cat >> "$seed/user-data" <<'EOF'
bootcmd:
  - [ln, -sf, /dev/null, /etc/systemd/system/systemd-networkd-wait-online.service]
  - [systemctl, daemon-reload]
EOF
  cat > "$seed/run.sh" <<'EOF'
#!/bin/bash
exec bash /mnt/s0/files/cch-provision.sh
EOF
else
  [[ "$3" =~ ^[0-9]+$ && "$4" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]
  cp "$HERE/build.sh" "$HERE/files/cch-packages" "$HERE/scripts/generate-manifest.py" "$seed/"
  printf '%s\n' "$3" > "$seed/image-size"
  printf '%s\n' "$4" > "$seed/snapshot"
  cat > "$seed/run.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
mkdir /mnt/cchout
mount -t virtiofs cchout /mnt/cchout
trap 'umount /mnt/cchout' EXIT
mkdir /mnt/cchout/repo /mnt/cchout/boot
kernel=$(uname -r)
cp "/boot/vmlinuz-$kernel" /mnt/cchout/boot/vmlinuz
cp "/boot/initrd.img-$kernel" /mnt/cchout/boot/initrd.img
findmnt --noheadings --output PARTUUID / > /mnt/cchout/boot/root-partuuid
test -s /mnt/cchout/boot/root-partuuid
if ! python3 -I /mnt/s0/generate-manifest.py --out /mnt/cchout/repo \
    --build-script /mnt/s0/build.sh --packages /mnt/s0/cch-packages \
    --image-size "$(cat /mnt/s0/image-size)" --snapshot "$(cat /mnt/s0/snapshot)" \
    > /var/log/cch-resolve.log 2>&1; then
  tail -n 40 /var/log/cch-resolve.log > /dev/hvc0
  exit 1
fi
printf '\nCCH-MANIFEST-READY\n' > /dev/hvc0
EOF
fi

cat >> "$seed/user-data" <<'EOF'
runcmd:
  - |
    set +e
    seed=$(blkid -t TYPE=iso9660 -o device | head -n1)
    mkdir -p /mnt/s0 && mount -o ro "$seed" /mnt/s0 && bash /mnt/s0/run.sh
    rc=$?
    umount /mnt/s0 2>/dev/null || true
    printf '\nCCH-SCRIPT-EXIT %s\n' "$rc" > /dev/hvc0
    exit "$rc"
power_state: {mode: poweroff, delay: now, condition: true}
EOF
hdiutil makehybrid -quiet -o "$out" -iso -joliet -default-volume-name cidata "$seed"
