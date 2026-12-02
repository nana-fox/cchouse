#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/bin" "$T/local/bin" "$T/local/share/cchouse" "$T/home"
cp "$HERE/files/claude" "$T/local/bin/claude"
printf '%s\n' 2.1.333 > "$T/local/share/cchouse/claude-code-version"

# Hermetic downloader and Linux-only command adapters for running this test on macOS.
export TEST_REAL_TIMEOUT="$(command -v timeout || command -v gtimeout || true)"
export TEST_REAL_FLOCK="$(command -v flock || true)"
cat > "$T/bin/flock" <<'SH'
#!/bin/bash
[ "$#" = 3 ] && [ "$1" = -w ] && [ "$3" = 9 ] || exit 64
printf '%s\n' "$2" >> "$TEST_FLOCK_WAIT"
if [ -n "$TEST_REAL_FLOCK" ]; then exec "$TEST_REAL_FLOCK" "$@"; fi
exec python3 - "$3" <<'PY'
import fcntl, sys
fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)
PY
SH
cat > "$T/bin/timeout" <<'SH'
#!/bin/bash
[ "$1" = --foreground ] || exit 64
printf '%s\n' "$2" >> "$TEST_TIMEOUT_SECONDS"
if [ "${TEST_INSTALL_TIMES_OUT:-0}" = 1 ]; then exit 124; fi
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
if [ -n "${TEST_INSTALL_EXIT:-}" ]; then exit "$TEST_INSTALL_EXIT"; fi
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
if [ "${TEST_INSTALL_NONEXECUTABLE:-0}" = 0 ]; then chmod +x "$HOME/.local/bin/claude"; fi
INSTALL
SH
chmod +x "$T/bin/"*
export HOME="$T/home" PATH="$T/bin:$PATH" TEST_DOWNLOADS="$T/downloads"
export TEST_TIMEOUT_SECONDS="$T/timeout-seconds" TEST_FLOCK_WAIT="$T/flock-wait"
unset CCH_CLAUDE_INSTALL_TIMEOUT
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

check_first_use() {
  local name="$1" expected_rc="$2" expected_timeout="$3" expected_message="$4"
  local actual_rc=0 timeout_seconds flock_wait expected_wait
  shift 4
  mkdir "$T/$name-home"
  : > "$T/$name-timeout"
  : > "$T/$name-flock"
  HOME="$T/$name-home" TEST_DOWNLOADS="$T/$name-downloads" \
    TEST_TIMEOUT_SECONDS="$T/$name-timeout" TEST_FLOCK_WAIT="$T/$name-flock" \
    "$@" "$wrapper" --version > "$T/$name-stdout" 2> "$T/$name-stderr" || actual_rc=$?
  timeout_seconds="$(cat "$T/$name-timeout")"
  flock_wait="$(cat "$T/$name-flock")"
  expected_wait=""
  if [ -n "$expected_timeout" ]; then expected_wait=$((expected_timeout + 30)); fi

  if [ "$actual_rc" != "$expected_rc" ] || [ "$timeout_seconds" != "$expected_timeout" ] ||
     [ "$flock_wait" != "$expected_wait" ] || ! grep -Fq "$expected_message" "$T/$name-stderr" ||
     { [ "$expected_rc" = 7 ] && ! grep -Fxq '<--version>' "$T/$name-stdout"; } ||
     { [ -z "$expected_timeout" ] && [ -e "$T/$name-downloads" ]; }; then
    printf 'FAIL %s: exit=%s (expected %s), timeout=%s (expected %s), flock=%s (expected %s)\n' \
      "$name" "$actual_rc" "$expected_rc" "$timeout_seconds" "$expected_timeout" "$flock_wait" "$expected_wait" >&2
    cat "$T/$name-stderr" >&2
    return 1
  fi
  printf 'PASS %s: exit=%s, timeout=%s, flock=%s\n' "$name" "$actual_rc" "$timeout_seconds" "$flock_wait"
}

install_message='正在从官方渠道安装 Claude Code（2.1.333），首次下载可能需要几分钟，请稍候…'
retry='请重新运行 claude 重试。'
failed=0
check_first_use default 7 600 "$install_message" env || failed=1
check_first_use slow 7 2 "$install_message" env CCH_CLAUDE_INSTALL_TIMEOUT=0002 TEST_INSTALL_DELAY=0.25 || failed=1
check_first_use timeout 124 1 "Claude Code 安装超时。$retry" \
  env CCH_CLAUDE_INSTALL_TIMEOUT=1 TEST_INSTALL_TIMES_OUT=1 || failed=1
check_first_use installer-error 42 600 "Claude Code 官方安装器返回错误（退出码 42）。$retry" \
  env TEST_INSTALL_EXIT=42 || failed=1
check_first_use no-executable 1 600 "未生成可执行文件。$retry" \
  env TEST_INSTALL_NONEXECUTABLE=1 || failed=1
check_first_use invalid-timeout 1 '' 'CCH_CLAUDE_INSTALL_TIMEOUT 必须为正整数' \
  env CCH_CLAUDE_INSTALL_TIMEOUT=0 || failed=1
check_first_use overflowing-timeout 1 '' 'CCH_CLAUDE_INSTALL_TIMEOUT 必须为正整数' \
  env CCH_CLAUDE_INSTALL_TIMEOUT=9223372036854775807 || failed=1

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
[ "$failed" = 0 ]
