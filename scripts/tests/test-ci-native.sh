#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1])
native = root / 'scripts/ci-native.sh'
select = root / 'scripts/select-latest-xcode.sh'
assert native.is_file() and select.is_file(), 'RED CI: locked native runner or latest Xcode selector is missing'
with tempfile.TemporaryDirectory(prefix='cch-ci-native-') as name:
    work = Path(name)
    apps = work / 'Xcode apps'
    for version in ('26.9', '26.10', '27.0'):
        xcode = apps / f'Xcode_{version}.app/Contents'
        tool = xcode / 'Developer/usr/bin/xcodebuild'
        tool.parent.mkdir(parents=True)
        tool.write_text('#!/bin/sh\nexit 0\n')
        (xcode / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': version}))
        if version != '27.0':
            tool.chmod(0o755)
    actual = subprocess.check_output(['bash', select, apps], text=True).strip()
    assert Path(actual) == (apps / 'Xcode_26.10.app/Contents/Developer').resolve()

    tools = work / 'bin'
    tools.mkdir()
    log = work / 'calls'
    mounts = work / 'mounts'
    real_python = sys.executable
    stub = tools / 'dispatch'
    stub.write_text(f'''#!{real_python}
import json, os, subprocess, sys, time
from pathlib import Path
tool = Path(sys.argv[0]).name
def record(entry):
    with open(os.environ['TEST_CALLS'], 'a') as stream:
        stream.write(json.dumps(entry) + '\\n')
if tool == 'uname':
    print(os.environ.get('TEST_ARCH', 'arm64'))
elif tool == 'nice':
    record(['nice', *sys.argv[1:]])
    args = sys.argv[1:]
    if len(args) >= 2 and args[0] == '-n':
        args = args[2:]
    os.execvp(args[0], args)
elif tool == 'python3':
    if any('run-shell-tests.py' in arg for arg in sys.argv[1:]):
        assert os.environ.get('CCH_HOSTILE') == '1', 'macOS shell runner must run with CCH_HOSTILE=1'
        for leaked in ('CCH_CI_MAC_SHELL', 'CCH_CI_NATIVE_MODE', 'CCH_SWIFT_PARALLEL', 'CCH_SWIFT_PARALLEL_WORKERS', 'CARGO_ENCODED_RUSTFLAGS', 'CCH_NETHELPER', 'RUSTFLAGS'):
            assert leaked not in os.environ, f'leaked env var into macOS shell runner: {{leaked}}'
        if os.environ.get('TEST_EXPECT_DEVNULL_STDIN') == '1':
            null_stat = os.stat('/dev/null')
            stdin_stat = os.fstat(0)
            assert (stdin_stat.st_dev, stdin_stat.st_ino) == (null_stat.st_dev, null_stat.st_ino), 'background macOS shell runner must detach stdin to /dev/null'
        record(['python3', *sys.argv[1:]])
        if os.environ.get('TEST_HANG_DIR'):
            hdir = Path(os.environ['TEST_HANG_DIR'])
            sleeper = subprocess.Popen(['sleep', '60'])
            (hdir / 'stub.pid').write_text(str(os.getpid()))
            (hdir / 'child.pid').write_text(str(sleeper.pid))
            print('stub-mac-shell-progress-before-term', flush=True)
            (hdir / 'ready').write_text('1')
            sleeper.wait()
            sys.exit(0)
        if os.environ.get('TEST_CONCURRENCY_DIR'):
            cdir = Path(os.environ['TEST_CONCURRENCY_DIR'])
            (cdir / 'shell-started').write_text('1')
            # The foreground runner creates and mounts a real APFS image before
            # entering the Swift stub. Keep both overlap markers mandatory.
            deadline = time.monotonic() + 180.0
            while time.monotonic() < deadline and not (cdir / 'swift-test-started').exists():
                time.sleep(0.02)
            assert (cdir / 'swift-test-started').exists(), 'macOS shell runner did not overlap with swift test'
        print('stub-mac-shell-output')
        if os.environ.get('TEST_MAC_SHELL_FAIL') == '1':
            print('stub-mac-shell-failure', file=sys.stderr)
            sys.exit(7)
        sys.exit(0)
    os.execv({real_python!r}, [{real_python!r}, *sys.argv[1:]])
elif tool in ('cargo', 'rustup', 'swift'):
    record([tool, *sys.argv[1:]])
    if tool == 'cargo':
        assert 'RUSTFLAGS' not in os.environ
        assert os.environ.get('CARGO_PROFILE_RELEASE_STRIP') == 'none'
        flags = os.environ['CARGO_ENCODED_RUSTFLAGS'].split(chr(31))
        assert '-Dwarnings' in flags
        assert '--remap-path-prefix=' + os.environ['HOME'] + '=/build' in flags
        assert '--remap-path-prefix=' + str(Path.cwd()) + '=/src' in flags
        assert any(flag.endswith('/registry=/deps') for flag in flags)
        if 'aarch64-unknown-linux-musl' in sys.argv:
            assert '-Clinker=rust-lld' in flags
            assert os.environ['CCH_GUESTD_BUILD'] == os.environ['TEST_COMMIT']
            assert sys.argv[sys.argv.index('--target-dir') + 1] == 'rust/target/linux'
            assert sys.argv[sys.argv.index('-p') + 1] == 'cch-guestd'
        else:
            assert '-Clinker=rust-lld' not in flags
    elif tool == 'swift':
        if sys.argv[1] == 'test' and sys.argv[sys.argv.index('--package-path') + 1] == 'app' and '--filter' not in sys.argv:
            path = Path(os.environ['CCH_CASE_SENSITIVE_ROOT'])
            (path / 'alias').write_text('lower')
            (path / 'Alias').write_text('upper')
            assert (path / 'alias').read_text() == 'lower'
            with open(os.environ['TEST_MOUNTS'], 'a') as stream:
                stream.write(str(path) + '\\n')
            if os.environ.get('TEST_CONCURRENCY_DIR'):
                cdir = Path(os.environ['TEST_CONCURRENCY_DIR'])
                (cdir / 'swift-test-started').write_text('1')
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline and not (cdir / 'shell-started').exists():
                    time.sleep(0.02)
                assert (cdir / 'shell-started').exists(), 'swift test did not overlap with macOS shell runner'
        if sys.argv[1] == 'test' and sys.argv[sys.argv.index('--package-path') + 1] == 'cli' and os.environ.get('TEST_HANG_DIR'):
            (Path(os.environ['TEST_HANG_DIR']) / 'swift-done').write_text('1')
        if os.environ.get('TEST_SWIFT_FAIL') == '1' and sys.argv[1] == 'test':
            sys.exit(9)
''')
    stub.chmod(0o755)
    for tool in ('uname', 'cargo', 'rustup', 'swift', 'nice', 'python3'):
        (tools / tool).symlink_to(stub.name)
    env = dict(os.environ, PATH=f'{tools}:{os.environ["PATH"]}', TEST_CALLS=str(log), TEST_MOUNTS=str(mounts),
               CARGO_ENCODED_RUSTFLAGS='ignored', CCH_APP_CACHE_HIT='', CCH_CLI_CACHE_HIT='',
               TEST_COMMIT=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip())
    for key in ('CCH_GATEWAY_LIB_DIR', 'CCH_NETHELPER', 'CCH_CASE_SENSITIVE_ROOT', 'CCH_CI_MAC_SHELL', 'CCH_CI_NATIVE_MODE', 'CCH_SWIFT_PARALLEL', 'CCH_SWIFT_PARALLEL_WORKERS'):
        env.pop(key, None)

    def run_raw(mode, expected=0, **extra):
        log.write_text('')
        mounts.write_text('')
        cmd = ['bash', native] if mode is None else ['bash', native, mode]
        result = subprocess.run(cmd, env=dict(env, **extra), capture_output=True, text=True)
        assert result.returncode == expected, f'expected {expected}, got {result.returncode}: stdout={result.stdout!r} stderr={result.stderr!r}'
        volume_paths = mounts.read_text().splitlines()
        if mode in ('test', 'swift', 'all') and expected in (0, 7, 9) and extra.get('CCH_CI_NATIVE_MODE') != 'mac-shell-only':
            assert len(volume_paths) == 1, 'App tests need one isolated APFS volume'
        elif mode == '--mac-shell-only' or extra.get('CCH_CI_NATIVE_MODE') == 'mac-shell-only':
            assert volume_paths == [], 'mac-shell-only must not mount an APFS volume'
        assert all(not Path(volume).parent.exists() for volume in volume_paths), 'Temporary APFS mount was not cleaned'
        return [json.loads(line) for line in log.read_text().splitlines()], result

    def run(mode, expected=0, **extra):
        return run_raw(mode, expected=expected, **extra)[0]

    def assert_swift(call, package):
        assert call[0] == 'swift' and call[call.index('--package-path') + 1] == package
        assert '--force-resolved-versions' in call and '--disable-index-store' in call
        assert '-warnings-as-errors' in call and '-fatal_warnings' in call

    cold = run('test')
    rustup = [['rustup', 'component', 'add', 'clippy'], ['rustup', 'target', 'add', 'aarch64-unknown-linux-musl']]
    assert cold[:2] == rustup
    assert [call[:2] for call in cold[2:]] == [['cargo', 'build'], ['cargo', 'clippy'], ['cargo', 'test'],
                                             ['cargo', 'build'], ['swift', 'test'], ['swift', 'test']]
    assert all('--locked' in call for call in cold[2:6])
    assert all('--release' in cold[index] for index in (2, 4, 5))
    assert '--all-targets' in cold[3] and cold[3][-2:] == ['-D', 'warnings']
    assert '--exclude' in cold[4] and cold[4][cold[4].index('--exclude') + 1] == 'cch-guestd', 'host cargo test must exclude cch-guestd (tested on Linux)'
    assert 'aarch64-unknown-linux-musl' in cold[5] and '--bins' in cold[5], 'musl release cross-compile must be preserved'
    assert_swift(cold[-2], 'app')
    assert_swift(cold[-1], 'cli')
    assert all('--skip-build' not in call for call in cold)
    assert all('--parallel' not in call for call in cold), 'CCH_SWIFT_PARALLEL must default to off'
    warm = run('test', CCH_APP_CACHE_HIT='true', CCH_CLI_CACHE_HIT='false')
    assert '--skip-build' in warm[-2] and '--skip-build' not in warm[-1]
    latest = run('build', CCH_APP_CACHE_HIT='true', CCH_CI_MAC_SHELL='1', CCH_SWIFT_PARALLEL='1')
    assert latest[:2] == rustup
    assert [call[:2] for call in latest[2:]] == [['cargo', 'build'], ['cargo', 'build'],
                                               ['swift', 'build'], ['swift', 'build']]
    assert 'aarch64-unknown-linux-musl' in latest[3] and '--release' in latest[3] and '--bins' in latest[3]
    assert all('--configuration' in call and 'release' in call and '--skip-build' not in call and '--parallel' not in call for call in latest[-2:])
    assert run('app-base', expected=2) == []
    assert run('test', expected=1, TEST_ARCH='x86_64') == []
    assert run('test', expected=9, TEST_SWIFT_FAIL='1') == cold[:-1]

    # Opt-in CCH_SWIFT_PARALLEL toggle passes --parallel --num-workers to swift test only.
    par_default = run('swift', CCH_SWIFT_PARALLEL='1')
    for call in par_default[-2:]:
        assert '--parallel' in call and call[call.index('--num-workers') + 1] == '2'
    par_custom = run('swift', CCH_SWIFT_PARALLEL='1', CCH_SWIFT_PARALLEL_WORKERS='3')
    for call in par_custom[-2:]:
        assert '--parallel' in call and call[call.index('--num-workers') + 1] == '3'
    run('swift', expected=2, CCH_SWIFT_PARALLEL='1', CCH_SWIFT_PARALLEL_WORKERS='0')
    run('swift', expected=2, CCH_SWIFT_PARALLEL='1', CCH_SWIFT_PARALLEL_WORKERS='abc')

    # Swift-only mode: host Rust build with --exclude cch-guestd and --features tokio/process, no clippy/cargo-test/musl.
    swift_only = run('swift')
    assert [call[:2] for call in swift_only] == [['cargo', 'build'], ['swift', 'test'], ['swift', 'test']]
    assert '--exclude' in swift_only[0] and 'cch-guestd' in swift_only[0]
    assert '--features' in swift_only[0] and 'tokio/process' in swift_only[0]
    assert_swift(swift_only[1], 'app')
    assert_swift(swift_only[2], 'cli')

    # CCH_CI_MAC_SHELL=1 (and 'all' mode): compile Swift tests first, detach stdin to /dev/null, overlap --lane macos.
    conc_dir = work / 'conc'
    conc_dir.mkdir()
    overlap_calls, overlap_res = run_raw('test', CCH_CI_MAC_SHELL='1', TEST_CONCURRENCY_DIR=str(conc_dir), TEST_EXPECT_DEVNULL_STDIN='1')
    assert 'stub-mac-shell-output' in overlap_res.stdout
    swift_builds = [i for i, c in enumerate(overlap_calls) if c[:3] == ['swift', 'build', '--build-tests']]
    assert len(swift_builds) == 2, f'expected app and cli build-tests: {overlap_calls}'
    assert_swift(overlap_calls[swift_builds[0]], 'app')
    assert_swift(overlap_calls[swift_builds[1]], 'cli')
    nice_idx = next(i for i, c in enumerate(overlap_calls) if c[0] == 'nice')
    py_idx = next(i for i, c in enumerate(overlap_calls) if c[0] == 'python3')
    assert swift_builds[1] < nice_idx, 'Swift build-tests must finish before background macOS shell runner starts'
    assert overlap_calls[nice_idx][:3] == ['nice', '-n', '10']
    assert overlap_calls[py_idx][-2:] == ['--lane', 'macos']
    swift_tests = [c for c in overlap_calls if c[:2] == ['swift', 'test']]
    assert len(swift_tests) == 2 and all('--skip-build' in c for c in swift_tests)

    # 'all' mode defaults CCH_CI_MAC_SHELL=1 to run full native + macOS shell lane on local M4.
    all_calls, all_res = run_raw('all', TEST_EXPECT_DEVNULL_STDIN='1')
    assert 'stub-mac-shell-output' in all_res.stdout
    assert any(c[0] == 'python3' and c[-2:] == ['--lane', 'macos'] for c in all_calls)

    # CCH_CI_MAC_SHELL=1 with exact caches skips swift build --build-tests.
    warm_overlap = run('test', CCH_CI_MAC_SHELL='1', CCH_APP_CACHE_HIT='true', CCH_CLI_CACHE_HIT='true')
    assert not any(c[:2] == ['swift', 'build'] for c in warm_overlap)
    assert any(c[0] == 'python3' and c[-2:] == ['--lane', 'macos'] for c in warm_overlap)

    # CCH_CI_MAC_SHELL=1 in swift mode (e.g. BaseManifest.swift PR) also overlaps macOS shell tests.
    swift_overlap, swift_overlap_res = run_raw('swift', CCH_CI_MAC_SHELL='1')
    assert 'stub-mac-shell-output' in swift_overlap_res.stdout
    assert any(c[:3] == ['swift', 'build', '--build-tests'] for c in swift_overlap)
    assert any(c[0] == 'python3' and c[-2:] == ['--lane', 'macos'] for c in swift_overlap)

    # Background macOS shell failure propagates even when Swift tests pass.
    _, bg_fail_res = run_raw('test', expected=7, CCH_CI_MAC_SHELL='1', TEST_MAC_SHELL_FAIL='1')
    assert 'stub-mac-shell-failure' in bg_fail_res.stdout
    assert 'macOS shell tests failed (exit 7)' in bg_fail_res.stderr

    # Swift test failure still reaps background macOS shell runner and exits with Swift's code.
    _, fg_fail_res = run_raw('test', expected=9, CCH_CI_MAC_SHELL='1', TEST_SWIFT_FAIL='1')
    assert 'stub-mac-shell-output' in fg_fail_res.stdout

    # --mac-shell-only and CCH_CI_NATIVE_MODE=mac-shell-only run only --lane macos without Rust/Swift.
    mac_only, mac_only_res = run_raw('--mac-shell-only')
    assert 'stub-mac-shell-output' in mac_only_res.stdout
    assert len(mac_only) == 1 and mac_only[0][0] == 'python3' and mac_only[0][-2:] == ['--lane', 'macos']
    mac_only_env = run('test', CCH_CI_NATIVE_MODE='mac-shell-only')
    assert len(mac_only_env) == 1 and mac_only_env[0][0] == 'python3' and mac_only_env[0][-2:] == ['--lane', 'macos']
    run('--mac-shell-only', expected=7, TEST_MAC_SHELL_FAIL='1')
    assert run('--mac-shell-only', expected=1, TEST_ARCH='x86_64') == []

    # SIGTERM while background macOS shell runner is still active must kill stub + descendants and flush progress log.
    hang_dir = work / 'hang'
    hang_dir.mkdir()
    log.write_text('')
    mounts.write_text('')
    hang_proc = subprocess.Popen(
        ['bash', native, 'test'],
        env=dict(env, CCH_CI_MAC_SHELL='1', TEST_HANG_DIR=str(hang_dir)),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    deadline = time.monotonic() + 15.0
    while time.monotonic() < deadline and not ((hang_dir / 'ready').exists() and (hang_dir / 'swift-done').exists()):
        time.sleep(0.05)
    assert (hang_dir / 'ready').exists() and (hang_dir / 'swift-done').exists(), 'background stub or swift test did not reach wait state'
    stub_pid = int((hang_dir / 'stub.pid').read_text().strip())
    child_pid = int((hang_dir / 'child.pid').read_text().strip())
    hang_proc.send_signal(signal.SIGTERM)
    hang_out, hang_err = hang_proc.communicate(timeout=10)
    assert hang_proc.returncode == 143, f'expected 143 on SIGTERM, got {hang_proc.returncode}: stdout={hang_out!r} stderr={hang_err!r}'
    assert 'stub-mac-shell-progress-before-term' in hang_out, f'interrupted macOS shell log was not flushed: {hang_out!r}'
    for label, pid in (('stub', stub_pid), ('sleep child', child_pid)):
        dead = False
        for _ in range(40):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                dead = True
                break
            time.sleep(0.05)
        assert dead, f'orphan {label} process {pid} survived SIGTERM'
    for volume in mounts.read_text().splitlines():
        assert not Path(volume).parent.exists(), 'Temporary APFS mount was not cleaned after SIGTERM'
print('ci-native: lockfiles, strict warnings, exact cache hit, macOS shell overlap, signal cleanup, release builds, failures and numeric Xcode selection passed')
PY
