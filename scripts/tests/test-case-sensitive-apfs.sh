#!/usr/bin/env bash
# A repeated TERM while the wrapper is detaching must not leave its volume, image or directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT/scripts/with-case-sensitive-apfs.sh" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

with tempfile.TemporaryDirectory() as tools:
    diskutil = Path(tools) / "diskutil"
    diskutil.write_text("""#!/bin/bash
[[ "$*" = 'image attach --help' ]] || exit 2
trap '' TERM
sleep 8 &
echo "$$ $!" > "$0.pids"
wait
echo 'diskutil probe ran to completion instead of timing out' >&2
exit 0
""")
    diskutil.chmod(0o755)
    # Only diskutil is fake. The fallback must mount a real case-sensitive volume.
    output = subprocess.check_output(
        ["bash", sys.argv[1], "sh", "-ec",
         'cd "$CCH_CASE_SENSITIVE_ROOT"; touch probe; test ! -e PROBE; pwd'],
        env=dict(os.environ, PATH=tools + os.pathsep + os.environ["PATH"]), text=True)
    mount = Path(output.strip())
    assert mount.name == "mount" and not mount.parent.exists(), mount
    for pid in diskutil.with_suffix(".pids").read_text().split():
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            continue
        raise AssertionError(f"diskutil probe left process {pid}")
print("PASS a hung diskutil probe and its child are killed and hdiutil mounts case-sensitive APFS")

for gap in (0.02, 0.1):
    proc = subprocess.Popen(["bash", sys.argv[1], "sh", "-c", 'echo "$CCH_CASE_SENSITIVE_ROOT"; exec sleep 60'],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True, start_new_session=True)
    try:
        mount = Path(proc.stdout.readline().strip())
        assert mount.name == "mount" and os.path.ismount(mount), mount
        os.killpg(proc.pid, signal.SIGTERM)
        time.sleep(gap)
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            pass
        assert proc.wait(timeout=30) == 143, proc.returncode
    finally:
        # One TERM lets the wrapper detach its volume; KILL only covers a wrapper that is stuck.
        for signum in (signal.SIGTERM, signal.SIGKILL):
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signum)
                    proc.wait(timeout=30)
                except (ProcessLookupError, PermissionError, subprocess.TimeoutExpired):
                    pass
        proc.stdout.close()
    assert not mount.parent.exists(), f"left {sorted(p.name for p in mount.parent.iterdir())} after a second TERM"
print("PASS a repeated TERM leaves no case-sensitive APFS volume, image or directory")
PY
