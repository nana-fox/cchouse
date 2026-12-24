#!/usr/bin/env bash
# Run one gh or git command for the release scripts and tell an explicit network error from any other failure.
#   release-github.sh read [--timeout SECONDS] COMMAND...
#       Read-only commands. Retried a few times after a network error; any other failure is final.
#   release-github.sh once COMMAND...
#       Commands that change GitHub. Never retried. Exit 75 means the network failed and the change may or may not
#       have been made, so the caller has to look at the remote state first.
# RELEASE_RETRY_LOG names a file that also receives every retry.
set -euo pipefail
exec python3 -I - "$@" <<'PY'
import os
import re
import signal
import subprocess
import sys
from datetime import datetime, timezone

NETWORK = re.compile(
    r"\bEOF\b|SSL_ERROR_SYSCALL|connection (?:was )?(?:reset|refused|closed|lost|aborted)|timed out|i/o timeout|"
    r"handshake timeout|could not resolve (?:host|proxy)|no such host|failed to connect to|couldn.t connect|"
    r"error connecting to|network is (?:unreachable|down)|no route to host|(?:recv|send) failure|"
    r"empty reply from server|broken pipe|(?:HTTP|returned error:) 50[234]\b", re.I)
# These win even when the same output also reports a dropped connection.
REFUSED = re.compile(
    r"(?:HTTP|returned error:) 4\d\d\b|authenticat|authoriz|credential|permission denied|"
    r"could not read (?:username|password)|certificate|x509|not found", re.I)

mode, *command = sys.argv[1:]
timeout = None
if command[0] == "--timeout":
    timeout, command = int(command[1]), command[2:]
delays = {"read": (5, 15, 30), "once": ()}[mode]
# Ctrl-C ends this process quietly. A caller that ignores the signal while cleaning up keeps ignoring it here.
if signal.getsignal(signal.SIGINT) is signal.default_int_handler:
    signal.signal(signal.SIGINT, signal.SIG_DFL)


def note(text):
    line = f"{' '.join(command[:2])}: {text}"
    print(line, file=sys.stderr, flush=True)
    if os.environ.get("RELEASE_RETRY_LOG"):
        with open(os.environ["RELEASE_RETRY_LOG"], "a") as log:
            print(f"{datetime.now(timezone.utc):%FT%TZ} {line}", file=log)


for attempt in range(1, len(delays) + 2):
    try:
        # Only the output of a successful attempt is passed on; a failed one can hold the first pages of a list.
        done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout,
                              env=dict(os.environ, LC_ALL="C"))
        code, output, error = done.returncode, done.stdout, done.stderr
    except subprocess.TimeoutExpired:
        code, output, error = 124, b"", f"{command[0]} timed out after {timeout}s\n".encode()
    sys.stderr.buffer.write(error)
    sys.stderr.flush()
    if code == 0:
        sys.stdout.buffer.write(output)
        sys.exit(0)
    message = error.decode(errors="replace")
    network = None if REFUSED.search(message) else NETWORK.search(message)
    if network and mode == "once":
        note(f"network error ({network[0]}), the result on GitHub is unknown")
        sys.exit(75)
    if not network or attempt > len(delays):
        if network:
            note(f"network error ({network[0]}), gave up after {attempt} attempts")
        sys.exit(code if code > 0 else 128 - code)
    delay = delays[attempt - 1]
    note(f"network error ({network[0]}), retrying in {delay}s (attempt {attempt + 1}/{len(delays) + 1})")
    subprocess.run(["sleep", str(delay)], check=True)
PY
