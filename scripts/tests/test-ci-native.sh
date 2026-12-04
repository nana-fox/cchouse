#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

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
    stub = tools / 'dispatch'
    stub.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
tool = Path(sys.argv[0]).name
if tool == 'uname':
    print(os.environ.get('TEST_ARCH', 'arm64'))
elif tool in ('cargo', 'rustup', 'swift'):
    with open(os.environ['TEST_CALLS'], 'a') as stream:
        stream.write(json.dumps([tool, *sys.argv[1:]]) + '\\n')
    if tool == 'cargo':
        assert os.environ.get('RUSTFLAGS') == '-D warnings'
        assert os.environ.get('CARGO_PROFILE_RELEASE_STRIP') == 'none'
        if 'aarch64-unknown-linux-musl' in sys.argv:
            flags = os.environ['CARGO_ENCODED_RUSTFLAGS'].split(chr(31))
            assert '-Dwarnings' in flags and '-Clinker=rust-lld' in flags
            assert '--remap-path-prefix=' + os.environ['HOME'] + '=/build' in flags
            assert '--remap-path-prefix=' + str(Path.cwd()) + '=/src' in flags
            assert any(flag.endswith('/registry=/deps') for flag in flags)
            assert os.environ['CCH_GUESTD_BUILD'] == os.environ['TEST_COMMIT']
            assert sys.argv[sys.argv.index('--target-dir') + 1] == 'rust/target/linux'
            assert sys.argv[sys.argv.index('-p') + 1] == 'cch-guestd'
        else:
            assert 'CARGO_ENCODED_RUSTFLAGS' not in os.environ
    elif tool == 'swift':
        if sys.argv[1] == 'test' and sys.argv[sys.argv.index('--package-path') + 1] == 'app' and '--filter' not in sys.argv:
            path = Path(os.environ['CCH_CASE_SENSITIVE_ROOT'])
            (path / 'alias').write_text('lower')
            (path / 'Alias').write_text('upper')
            assert (path / 'alias').read_text() == 'lower'
            with open(os.environ['TEST_MOUNTS'], 'a') as stream:
                stream.write(str(path) + '\\n')
        if os.environ.get('TEST_SWIFT_FAIL') == '1':
            sys.exit(9)
        if '--filter' in sys.argv and os.environ.get('TEST_SKIP_APP_BASE') != '1':
            assert Path(os.environ['CCH_OFFICIAL_BASE_ARCHIVE']).is_file()
            assert len(os.environ['CCH_OFFICIAL_BASE_SHA256']) == 64
            print("Test Case '-[CCHouseKitTests.BaseInstallerTests testOfficialArchiveInstallsSparse]' passed (1.0 seconds).")
''')
    stub.chmod(0o755)
    for tool in ('uname', 'cargo', 'rustup', 'swift'):
        (tools / tool).symlink_to(stub.name)
    env = dict(os.environ, PATH=f'{tools}:{os.environ["PATH"]}', TEST_CALLS=str(log), TEST_MOUNTS=str(mounts),
               CARGO_ENCODED_RUSTFLAGS='ignored', CCH_APP_CACHE_HIT='', CCH_CLI_CACHE_HIT='',
               TEST_COMMIT=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip())
    env.pop('CCH_GATEWAY_LIB_DIR', None)
    env.pop('CCH_NETHELPER', None)
    env.pop('CCH_CASE_SENSITIVE_ROOT', None)

    def run(mode, expected=0, **extra):
        log.write_text('')
        mounts.write_text('')
        result = subprocess.run(['bash', native, mode], env=dict(env, **extra), capture_output=True, text=True)
        assert result.returncode == expected, result.stderr
        volume_paths = mounts.read_text().splitlines()
        if mode == 'test' and expected in (0, 9):
            assert len(volume_paths) == 1, 'App tests need one isolated APFS volume'
        assert all(not Path(volume).parent.exists() for volume in volume_paths), 'Temporary APFS mount was not cleaned'
        return [json.loads(line) for line in log.read_text().splitlines()]

    def assert_swift(call, package):
        assert call[0] == 'swift' and call[call.index('--package-path') + 1] == package
        assert '--force-resolved-versions' in call and '--disable-index-store' in call
        assert '-warnings-as-errors' in call and '-fatal_warnings' in call

    cold = run('test')
    rustup = [['rustup', 'component', 'add', 'clippy'], ['rustup', 'target', 'add', 'aarch64-unknown-linux-musl']]
    assert cold[:2] == rustup
    assert [call[:2] for call in cold[2:]] == [['cargo', 'build'], ['cargo', 'clippy'], ['cargo', 'test'],
                                             ['cargo', 'clippy'], ['cargo', 'build'], ['swift', 'test'], ['swift', 'test']]
    assert all('--locked' in call for call in cold[2:7])
    assert all('--release' in cold[index] for index in (2, 4, 6))
    assert all('--all-targets' in cold[index] and cold[index][-2:] == ['-D', 'warnings'] for index in (3, 5))
    assert_swift(cold[-2], 'app')
    assert_swift(cold[-1], 'cli')
    assert all('--skip-build' not in call for call in cold)
    warm = run('test', CCH_APP_CACHE_HIT='true', CCH_CLI_CACHE_HIT='false')
    assert '--skip-build' in warm[-2] and '--skip-build' not in warm[-1]
    latest = run('build', CCH_APP_CACHE_HIT='true')
    assert latest[:2] == rustup
    assert [call[:2] for call in latest[2:]] == [['cargo', 'build'], ['cargo', 'clippy'], ['cargo', 'build'],
                                               ['swift', 'build'], ['swift', 'build']]
    assert all('--configuration' in call and 'release' in call and '--skip-build' not in call for call in latest[-2:])
    archive = work / 'official.tar.zst'
    archive.touch()
    base_env = dict(CCH_OFFICIAL_BASE_ARCHIVE=str(archive), CCH_OFFICIAL_BASE_SHA256='d' * 64)
    base = run('app-base', **base_env)
    assert [call[:2] for call in base] == [['cargo', 'build'], ['swift', 'test']]
    assert_swift(base[1], 'app')
    assert 'testOfficialArchiveInstallsSparse' in base[1]
    assert run('app-base', expected=1, TEST_SKIP_APP_BASE='1', **base_env)
    rust = work / 'prebuilt'
    rust.mkdir()
    (rust / 'libcch_gateway.a').touch()
    helper = rust / 'cch-nethelper'
    helper.touch()
    helper.chmod(0o755)
    reused = run('app-base', CCH_GATEWAY_LIB_DIR=str(rust), **base_env)
    assert [call[:2] for call in reused] == [['swift', 'test']]
    assert_swift(reused[0], 'app')
    helper.chmod(0o600)
    assert run('app-base', expected=1, CCH_GATEWAY_LIB_DIR=str(rust), **base_env) == []
    assert run('test', expected=1, TEST_ARCH='x86_64') == []
    assert run('test', expected=9, TEST_SWIFT_FAIL='1') == cold[:-1]
print('ci-native: lockfiles, strict warnings, exact cache hit, release builds, failures and numeric Xcode selection passed')
PY
