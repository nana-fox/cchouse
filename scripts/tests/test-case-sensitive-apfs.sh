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
import time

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
