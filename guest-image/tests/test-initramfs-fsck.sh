#!/usr/bin/env bash
set -euo pipefail
files="$(cd "$(dirname "$0")/../files" && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

GRUB_CMDLINE_LINUX_DEFAULT=quiet
. "$files/grub-99-cch.cfg"
failed=0
for arg in quiet console=hvc0 ipv6.disable=1 fsck.repair=yes; do
  case " $GRUB_CMDLINE_LINUX_DEFAULT " in
    *" $arg "*) ;;
    *) echo "missing kernel argument: $arg" >&2; failed=1 ;;
  esac
done

# Run only the boot configuration step with fixture files and command stand-ins.
sed -n '/^step initramfs$/,/^update-grub$/p' "$files/cch-provision.sh" |
  sed 's|/etc/fstab|fstab|g; s|/boot/|boot/|g; s|/sbin/e2fsck|bin/e2fsck|g' > step.sh
grep -qx 'update-grub' step.sh || { echo 'missing initramfs step before update-grub' >&2; exit 1; }
test "$failed" = 0

mkdir bin boot
touch bin/e2fsck
chmod +x bin/e2fsck
step() { :; }
update-initramfs() { echo "rebuild $*" >> trace; return "${rebuild_rc:-0}"; }
lsinitramfs() { echo "list $1" >> trace; cat "$1"; return "${list_rc:-0}"; }
update-grub() { echo grub >> trace; }
export -f step update-initramfs lsinitramfs update-grub
run_step() {
  : > trace
  bash -euo pipefail step.sh
}
reject() {
  if run_step > log 2>&1 || grep -qx grub trace; then
    echo "failed to reject $1" >&2
    exit 1
  fi
}

printf '%s\n' '# / ext4 defaults 0 0' 'LABEL=root / ext4 defaults 0 1' \
  'cchshare /mnt/share virtiofs rw,nofail 0 0' > fstab
cp fstab original
reject 'no initrd'
test "$(cat trace)" = 'rebuild -u -k all'
printf '%s\n' sbin/e2fsck > boot/initrd.img-a
# A short-circuiting grep can give the listing producer SIGPIPE under pipefail.
awk 'BEGIN { for (i = 0; i < 10000; ++i) print "usr/lib/modules/" i }' >> boot/initrd.img-a
printf '%s\n' usr/sbin/fsck.ext4 > boot/initrd.img-b
run_step
printf '%s\n' 'rebuild -u -k all' 'list boot/initrd.img-a' 'list boot/initrd.img-b' grub > expected
cmp expected trace
cmp original fstab
rebuild_rc=1 reject 'rebuild failure'
list_rc=1 reject 'listing failure despite matching output'
printf '%s\n' usr/sbin/fsck sbin/fsckXext4 usr/sbin/e2fsck.bak bin/e2fsck > boot/initrd.img-b
reject 'second initrd missing an ext4 checker'
printf '%s\n' sbin/fsck.ext4 > boot/initrd.img-b
printf '%s\n' usr/sbin/e2fsck > boot/initrd.img-a
run_step
printf '%s\n' '# / ext4 defaults 0 1' 'LABEL=root / ext4 defaults 0 0' > fstab
reject 'disabled root pass'
printf '%s\n' 'LABEL=boot /boot ext4 defaults 0 1' > fstab
reject 'missing root entry'
cp original fstab
rm bin/e2fsck
reject 'missing e2fsprogs'
echo 'initramfs fsck checks passed'
