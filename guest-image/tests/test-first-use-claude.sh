#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/bin" "$T/local/bin" "$T/local/share/cchouse" "$T/home"
cp "$HERE/files/claude" "$T/local/bin/claude"
printf '%s\n' 2.1.333 > "$T/local/share/cchouse/claude-code-version"

# Hermetic downloader and Linux-only command adapters for running this test on macOS.
export TEST_REAL_TIMEOUT="$(command -v timeout || command -v gtimeout || true)"
if ! command -v flock >/dev/null; then
  cat > "$T/bin/flock" <<'PY'
#!/usr/bin/env python3
import fcntl, sys
fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX)
PY
fi
cat > "$T/bin/timeout" <<'SH'
#!/bin/bash
[ "$1" = --foreground ] && [ "$2" = 300 ] || exit 64
if [ -n "$TEST_REAL_TIMEOUT" ]; then exec "$TEST_REAL_TIMEOUT" "$@"; fi
shift 2
exec "$@"
SH
cat > "$T/bin/curl" <<'SH'
#!/bin/bash
set -eu
printf 'download\n' >> "$TEST_DOWNLOADS"
[ "${TEST_OFFLINE:-0}" = 0 ] || exit 28
while [ "$1" != -o ]; do shift; done
[ "$3" = 'https://claude.ai/install.sh' ]
cat > "$2" <<'INSTALL'
#!/bin/bash
set -eu
[ "$1" = 2.1.333 ]
[ ! -t 0 ]
if read -r unexpected || ( : <&9 ) 2>/dev/null; then exit 65; fi
sleep "${TEST_INSTALL_DELAY:-0}"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/claude" <<'CLI'
#!/bin/bash
if [ "${1:-}" = update ]; then
  python3 - "$HOME/.local/state/cchouse/claude-install.lock" <<'PY'
import fcntl, sys
with open(sys.argv[1]) as lock:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
PY
  exit $?
fi
printf '<%s>\n' "$@"
exit 7
CLI
chmod +x "$HOME/.local/bin/claude"
INSTALL
SH
chmod +x "$T/bin/"*
export HOME="$T/home" PATH="$T/bin:$PATH" TEST_DOWNLOADS="$T/downloads"
wrapper="$T/local/bin/claude"

[ "$(CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 "$wrapper" auth status --json)" = '{"loggedIn":false}' ]
[ ! -e "$TEST_DOWNLOADS" ]
rc=0
TEST_OFFLINE=1 "$wrapper" --version > "$T/offline" 2>&1 || rc=$?
[ "$rc" = 69 ]
grep -q '请先为账号环境联网' "$T/offline"
[ ! -e "$HOME/.local/bin/claude" ]

rc=0
"$wrapper" --flag 'two words' > "$T/args" 2> "$T/install" || rc=$?
[ "$rc" = 7 ]
printf '<--flag>\n<two words>\n' | cmp -s - "$T/args"
rc=0
"$wrapper" arg > "$T/args" 2> "$T/reuse" || rc=$?
[ "$rc" = 7 ]
[ "$(wc -l < "$TEST_DOWNLOADS" | tr -d ' ')" = 2 ]

# Run two independent controlling terminals with TOSTOP enabled. The installer
# must receive EOF on stdin and serialize both contenders through one download.
mkdir "$T/concurrent-home"
HOME="$T/concurrent-home" TEST_DOWNLOADS="$T/concurrent-downloads" TEST_INSTALL_DELAY=0.25 \
  python3 -I - "$wrapper" <<'PY'
import errno, os, pty, select, signal, subprocess, sys, termios, time

wrapper = sys.argv[1]

def launch(argument):
    pid, fd = pty.fork()
    if pid == 0:
        attributes = termios.tcgetattr(0)
        attributes[3] |= termios.TOSTOP
        termios.tcsetattr(0, termios.TCSANOW, attributes)
        os.execl(wrapper, wrapper, argument)
    return pid, fd, argument

def collect(child):
    pid, fd, argument = child
    output = bytearray()
    deadline = time.monotonic() + 10
    try:
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 0.2)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not chunk:
                break
            output.extend(chunk)
        else:
            raise AssertionError('first-use installer hung on a controlling PTY')
        _, status = os.waitpid(pid, 0)
        active.remove(pid)
        assert os.waitstatus_to_exitcode(status) == 7, output
        assert f'<{argument}>'.encode() in output, output
    finally:
        os.close(fd)

children = [launch('first terminal'), launch('second terminal')]
active = {pid for pid, _, _ in children}
try:
    for child in children:
        collect(child)
finally:
    for pid in active:
        try:
            os.killpg(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
with open(os.environ['TEST_DOWNLOADS']) as log:
    assert log.readlines() == ['download\n']
subprocess.run([wrapper, 'update'], check=True, timeout=5)
PY
echo 'first-use Claude: two foreground PTYs share one installation and the update path acquires no retained lock'
