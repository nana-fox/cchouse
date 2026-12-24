#!/bin/bash
# Runs once inside the builder VM (cloud-init runcmd, root). Prints CCH-* markers on hvc0.
set -euo pipefail
LOG=/var/log/cch-provision.log
exec >>"$LOG" 2>&1
# Reopen hvc0 per write: the hvc0 getty vhangup()s the tty, so a long-lived fd would turn every marker into EIO.
say() { { printf '\n%s\n' "$*" > /dev/hvc0; } 2>/dev/null || true; }
step() { echo "== $*"; say "CCH-STEP $*"; }
fail() {
  say "CCH-PROVISION-FAILED line $1: $2"
  tail -n 40 "$LOG" | while IFS= read -r l; do say "  | $l"; done
}
trap 'fail "$LINENO" "$BASH_COMMAND"' ERR
export DEBIAN_FRONTEND=noninteractive

step seed
SEED=$(blkid -t TYPE=iso9660 -o device | head -n1)
mkdir -p /mnt/seed && mount -o ro "$SEED" /mnt/seed
F=/mnt/seed/files

install_offline_packages() (
  set -e
  mkdir -p /mnt/cchdeb
  mount -t virtiofs -o ro cchdeb /mnt/cchdeb
  apt_root=$(mktemp -d /run/cch-apt.XXXXXX)
  trap 'rm -rf "$apt_root"; umount /mnt/cchdeb' EXIT
  chmod 0755 "$apt_root"
  mkdir "$apt_root/lists" "$apt_root/archives"
  printf '%s\n' 'deb [trusted=yes] file:/mnt/cchdeb ./' > "$apt_root/sources.list"
  # APT sees only the verified local repository. Original sources and apt state stay in place.
  local_apt=(
    -o "Dir::Etc::sourcelist=$apt_root/sources.list" -o Dir::Etc::sourceparts=-
    -o "Dir::State::lists=$apt_root/lists" -o "Dir::Cache::archives=$apt_root/archives"
    -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=
  )
  apt-get "${local_apt[@]}" update --error-on=any
  step apt-install-start
  apt-get "${local_apt[@]}" install -y --no-install-recommends --no-remove "$@"
  step apt-install-end
)

step packages
mapfile -t packages < "$F/cch-packages"
offline=0
if [ -e "$F/offline-provision" ]; then
  offline=1
  test "$(ls /sys/class/net)" = lo
  step 'guest-network loopback-only'
  # Capture the base image's stock sources before APT sees the temporary repository.
  sources_sha=$(sha256sum /etc/apt/sources.list.d/debian.sources | cut -d' ' -f1)
  install_offline_packages "${packages[@]}"
  echo "$sources_sha  /etc/apt/sources.list.d/debian.sources" | sha256sum --check
  step "apt-sources-sha256 $sources_sha"
else
  apt-get update
  apt-get install -y --no-install-recommends "${packages[@]}"
  apt-get -y full-upgrade
fi

step guest-binaries
for f in cch-guestd cch-open-url; do
  if [ -f "/mnt/seed/bin/$f" ]; then
    install -m 0755 "/mnt/seed/bin/$f" "/usr/local/bin/$f"
  fi
done
for f in cch-chromium cch-resize-watch cch-set-display-scale cch-statusline; do install -m 0755 "$F/$f" /usr/local/bin/$f; done
install -m 0755 "$F/claude" /usr/local/bin/claude
install -D -m 0644 "$F/claude-code-version" /usr/local/share/cchouse/claude-code-version
if [ -f "$F/cch-guestd-launch" ]; then
  install -m 0755 "$F/cch-guestd-launch" /usr/local/bin/cch-guestd-launch
fi
install -m 0644 "$F/cch-guestd.service" /etc/systemd/system/cch-guestd.service
for f in cch-x-session cch-ime-bridge cch-desktop-session-probe cch-desktop-shutdown \
  cch-desktop-package cch-desktop-client cch-normal-boot; do
  install -m 0755 "$F/$f" /usr/local/bin/"$f"
done
ln -s cch-desktop-client /usr/local/bin/cch-desktop-browser
install -m 0755 -d /usr/local/lib/cchouse/desktop-bin
ln -s /usr/local/bin/cch-desktop-client /usr/local/lib/cchouse/desktop-bin/xdg-open
install -m 0644 "$F/cch-desktop-shutdown.service" /etc/systemd/system/cch-desktop-shutdown.service
install -Dm0644 "$F/cch-desktop-memory.conf" /etc/systemd/user/app.slice.d/90-cch-desktop.conf
install -Dm0644 "$F/cch-logind.conf" /etc/systemd/logind.conf.d/zz-cch-desktop.conf
for unit in getty@tty1.service ssh.service cch-ssh-hostkeys.service cch-desktop-shutdown.service; do
  install -Dm0644 "$F/cch-normal-boot.conf" "/etc/systemd/system/$unit.d/90-cch-normal.conf"
done
for unit in gnome-keyring-daemon xdg-desktop-portal xdg-document-portal xdg-permission-store; do
  install -Dm0644 "$F/cch-session-slice.conf" "/etc/systemd/user/$unit.service.d/90-cch-desktop.conf"
done
install -Dm0644 "$F/cch-portal-gtk.conf" /etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf
install -Dm0644 "$F/cch-desktop.desktop" /usr/local/share/applications/cch-desktop.desktop
install -m 0644 "$F/cch-desktop-mimeapps.list" /etc/xdg/mimeapps.list
install -d -o root -g root -m 0755 /etc/xdg/autostart
install -Dm0644 "$F/cch-desktop-portals.conf" /etc/xdg/xdg-desktop-portal/openbox-portals.conf
if [ ! -e /usr/sbin/policy-rc.d ] && [ ! -L /usr/sbin/policy-rc.d ]; then
  install -m 0755 "$F/cch-policy-rc-placeholder" /usr/sbin/policy-rc.d
fi
printf '\n\n[include]\n\tpath = /run/cch-guestd/gitconfig\n' >> /etc/gitconfig
chmod 0644 /etc/gitconfig
install -m 0644 "$F/cch-ssh-hostkeys.service" /etc/systemd/system/cch-ssh-hostkeys.service
install -m 0755 "$F/cch-netmode" /usr/local/bin/cch-netmode
install -m 0644 "$F/cch-netmode.service" /etc/systemd/system/cch-netmode.service
install -m 0644 -D "$F/autologin.conf" /etc/systemd/system/getty@tty1.service.d/autologin.conf
install -m 0644 "$F/profile-cch.sh" /etc/profile.d/cch.sh
echo 'BROWSER=/usr/local/bin/cch-open-url' >> /etc/environment
install -m 0644 "$F/sshd-cch.conf" /etc/ssh/sshd_config.d/90-cch.conf
install -m 0644 "$F/sysctl-90-cch.conf" /etc/sysctl.d/90-cch.conf
install -m 0644 "$F/modules-cch.conf" /etc/modules-load.d/cch.conf
install -m 0644 "$F/grub-99-cch.cfg" /etc/default/grub.d/99-cch.cfg

step user-files
H=/home/claude
# Parents first and owned by claude: `install -D` would create them as root (breaks Chromium's profile + the installer).
install -o claude -g claude -m 0755 -d $H/.config $H/.config/openbox
# Electron registers its generic default in mimeapps.list. XDG looks up the
# Openbox defaults in this same directory first.
install -o claude -g claude -m 0644 "$F/cch-desktop-mimeapps.list" "$H/.config/openbox-mimeapps.list"
install -o claude -g claude -m 0700 -d $H/.claude
install -o claude -g claude -m 0644 "$F/openbox-rc.xml" $H/.config/openbox/rc.xml
install -o claude -g claude -m 0644 "$F/openbox-autostart" $H/.config/openbox/autostart
install -o claude -g claude -m 0644 "$F/bash_profile" $H/.bash_profile
echo 'exec /usr/local/bin/cch-x-session' > $H/.xinitrc && chown claude:claude $H/.xinitrc
install -o claude -g claude -m 0644 "$F/claude-settings.json" $H/.claude/settings.json
if [ -s /mnt/seed/authorized_keys ]; then
  install -o claude -g claude -m 0700 -d $H/.ssh
  install -o claude -g claude -m 0600 /mnt/seed/authorized_keys $H/.ssh/authorized_keys
fi

step claude-code
CLAUDE_PIN="$(tr -d '[:space:]' < "$F/claude-code-version")"
[[ "$CLAUDE_PIN" =~ ^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,6}$ ]]
case "$(cat "$F/bake-claude")" in
  0)
    if [ -e "$H/.local/bin/claude" ] || [ -L "$H/.local/bin/claude" ] ||
       [ -e "$H/.local/share/claude" ] || [ -L "$H/.local/share/claude" ]; then
      echo 'Claude Code already present in an unbaked image' >&2
      exit 1
    fi
    step 'claude-version on_first_use'
    ;;
  1)
    GOT="$(su - claude -c 'CCH_ALLOW_VM_CLAUDE_INSTALL=1 /usr/local/bin/claude --version' | head -n1)"
    [[ "$GOT" == "$CLAUDE_PIN" || "$GOT" == "$CLAUDE_PIN (Claude Code)" ]]
    step "claude-version $GOT"
    ;;
  *) exit 1 ;;
esac

test -z "$(find $H -not -user claude -print -quit)"
step system
systemctl enable cch-guestd.service cch-ssh-hostkeys.service cch-netmode.service cch-desktop-shutdown.service ssh.service
systemctl set-default multi-user.target
# hvc0 is the host's output-only console log: no login prompt there (and no vhangup eating markers).
systemctl mask serial-getty@hvc0.service
systemctl mask apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service
mkdir -p /mnt/share /mnt/cchclaude /mnt/cchbin /mnt/cchapps /mnt/cchappmeta
grep -q '^cchbin ' /etc/fstab || echo 'cchbin /mnt/cchbin virtiofs ro,nofail,x-systemd.device-timeout=3 0 0' >> /etc/fstab
grep -q '^cchshare ' /etc/fstab || echo 'cchshare /mnt/share virtiofs rw,nofail,x-systemd.device-timeout=3 0 0' >> /etc/fstab
grep -q '^cchclaude ' /etc/fstab || echo 'cchclaude /mnt/cchclaude virtiofs ro,nofail,x-systemd.device-timeout=3 0 0' >> /etc/fstab
# M2a: each shared folder is ~/share/<alias> (bind of the virtiofs root); the empty dir stays when nothing is shared.
install -o claude -g claude -m 0755 -d $H/share
grep -q '^/mnt/share ' /etc/fstab || echo "/mnt/share $H/share none bind,nofail,x-systemd.requires-mounts-for=/mnt/share 0 0" >> /etc/fstab

step network
rm -f /etc/netplan/*.yaml
install -m 0600 "$F/netplan-90-cch.yaml" /etc/netplan/90-cch.yaml
touch /etc/cloud/cloud-init.disabled

step scrub
# Per-clone identity: SSH host keys regenerate on first boot, machine-id is re-created by systemd.
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
cloud-init clean --logs || true
apt-get -y autoremove
apt-get clean

step initramfs
# The base supplies e2fsprogs. Rebuild after package changes with the final root mounted.
test -x /sbin/e2fsck
awk '$1 !~ /^#/ && $2 == "/" { roots++; pass = $6 } END { exit !(roots == 1 && pass == 1) }' /etc/fstab
update-initramfs -u -k all
for initrd in /boot/initrd.img-*; do
  [ -f "$initrd" ] || { echo "Missing initrd: $initrd" >&2; false; }
  # Read the whole listing so pipefail also catches late lsinitramfs errors.
  lsinitramfs "$initrd" | grep -E '^(usr/)?sbin/(e2fsck|fsck\.ext4)$' >/dev/null ||
    { echo "Cannot verify ext4 checker in $initrd" >&2; false; }
done
update-grub

rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* $H/.cache
journalctl --rotate && journalctl --vacuum-time=1s || true
umount /mnt/seed
sync
step fstrim-start
if [ "$offline" = 1 ]; then
  fstrim -v /
else
  fstrim -av || true
fi
step fstrim-end
say "CCH-PROVISIONED"
