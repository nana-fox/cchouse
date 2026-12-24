#!/usr/bin/env bash
# Run App tests on a real, private case-sensitive APFS volume.
set -euo pipefail

# Keep account control.sock paths within sockaddr_un's path limit.
work="$(mktemp -d /tmp/cch-apfs.XXXXXX)"
mount="$work/mount"
image="$work/cases.sparseimage"
cleanup() {
  local status=$?
  trap '' HUP INT TERM # A second signal must not cut the detach and removal short.
  if [ -d "$mount" ] && ! rmdir "$mount" 2>/dev/null; then
    if ! hdiutil detach "$mount" -quiet; then
      echo "case-sensitive APFS: could not detach $mount" >&2
      exit 1
    fi
    if [ -d "$mount" ]; then rmdir "$mount"; fi
  fi
  rm -f -- "$image"
  rmdir "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$mount"
hdiutil create -quiet -type SPARSE -size 128m -fs 'Case-sensitive APFS' -volname 'cchouse tests' "$image"
# Even --help can hang waiting for storagekitd. Bound just the probe, never the mount.
if python3 -I - >/dev/null 2>&1 <<'PY'
import os
import signal
import subprocess
import sys

# Let the wrapper handle cancellation once this bounded probe has reaped its child.
for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, signal.SIG_IGN)
with subprocess.Popen(["diskutil", "image", "attach", "--help"],
                      stdin=subprocess.DEVNULL, start_new_session=True) as probe:
    try:
        sys.exit(probe.wait(timeout=3))
    except subprocess.TimeoutExpired:
        os.killpg(probe.pid, signal.SIGKILL)
        sys.exit(1)
PY
then
  diskutil image attach --mountOptions nobrowse --mountPoint "$mount" "$image" >/dev/null
else
  hdiutil attach "$image" -quiet -nobrowse -mountpoint "$mount"
fi
if [ "$(stat -f %d "$mount")" = "$(stat -f %d "$work")" ]; then
  echo 'case-sensitive APFS: isolated test volume did not mount' >&2
  exit 1
fi

CCH_CASE_SENSITIVE_ROOT="$mount" "$@"
