#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
dispatcher = r'''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
if tool == 'release-fixture':
    tool, *args = args
root = Path.cwd()
with open(os.environ['TEST_EVENTS'], 'a') as events:
    events.write(json.dumps([tool, *args]) + '\n')

target = root / 'rust/target/release'
gateway = target / 'libcch_gateway.a'
helper = target / 'cch-nethelper'
app = root / 'app/build/cchouse.app'
plist = 'app/Resources/Info.plist'

if tool == 'cargo':
    assert 'CARGO_ENCODED_RUSTFLAGS' not in os.environ
    assert os.environ['CARGO_PROFILE_RELEASE_STRIP'] == 'none'
    assert os.environ['CARGO_TERM_COLOR'] == 'never'
    assert os.environ['MACOSX_DEPLOYMENT_TARGET'] == '14.0'
    assert os.environ['CCH_NETHELPER'] == str(helper)
    assert os.environ['RUSTFLAGS'].split() == [
        '-D', 'warnings', f'--remap-path-prefix={os.environ["HOME"]}=/home', f'--remap-path-prefix={root}=/src',
    ]
    if args[0] == 'build':
        assert args[1:] == ['--manifest-path', str(root / 'rust/Cargo.toml'), '--workspace', '--locked', '--release'], args
        target.mkdir(parents=True)
        gateway.touch()
        helper.touch(mode=0o755)
    else:
        assert args == ['test', '--manifest-path', str(root / 'rust/Cargo.toml'), '--workspace', '--locked', '--release', '--', '--test-threads=1'], args
        assert gateway.is_file() and os.access(helper, os.X_OK)
elif tool in ('swift', 'build-app'):
    assert 'CCH_GATEWAY_LIB_DIR' not in os.environ
    if not gateway.is_file() or not os.access(helper, os.X_OK):
        sys.exit(f'{tool}: missing rust/target/release/libcch_gateway.a or executable cch-nethelper')
    assert os.environ['CCH_NETHELPER'] == str(helper)
    if tool == 'swift':
        assert args == ['test', '--package-path', 'app', '-Xswiftc', '-warnings-as-errors'], args
    else:
        (app / 'Contents').mkdir(parents=True)
        shutil.copyfile(plist, app / 'Contents/Info.plist')
elif tool == 'build-dmg':
    assert args[:2] == ['v0.1.6', '--out'], args
    assert (app / 'Contents/Info.plist').is_file()
    (Path(args[2]) / 'cchouse-v0.1.6-arm64.dmg').write_bytes(b'fixture disk image')
elif tool == 'hdiutil':
    mount = Path(args[args.index('-mountpoint') + 1] if args[0] == 'attach' else args[1])
    if args[0] == 'attach':
        assert Path(args[1]).is_file() and '-readonly' in args
        shutil.copytree(app, mount / app.name)
    else:
        assert args[0] == 'detach', args
        shutil.rmtree(mount / app.name)
elif tool == 'codesign':
    assert args[:3] == ['--verify', '--deep', '--strict'], args
    assert (Path(args[3]) / 'Contents/Info.plist').is_file()
'''

with tempfile.TemporaryDirectory(prefix='cch-release-') as name:
    work = Path(name).resolve()
    root = work / 'repo'
    scripts = root / 'scripts'
    scripts.mkdir(parents=True)
    shutil.copyfile(source / 'scripts/release.sh', scripts / 'release.sh')
    plist = root / 'app/Resources/Info.plist'
    plist.parent.mkdir(parents=True)
    plist.write_bytes(plistlib.dumps({'CFBundleShortVersionString': '0.1.6'}))
    (root / 'rust').mkdir()
    shutil.copyfile(source / 'rust/Cargo.toml', root / 'rust/Cargo.toml')
    (root / '.gitignore').write_text('/rust/target/\n/app/build/\n')
    for path, event in [
        ('app/scripts/build-app.sh', 'build-app'),
        ('guest-image/tests/test-first-use-claude.sh', 'guest-tests'),
        ('scripts/tests/test-build-dmg.sh', 'dmg-tests'),
        ('scripts/tests/test-release.sh', 'release-tests'),
        ('scripts/privacy-audit.sh', 'privacy-audit'),
        ('scripts/build-dmg.sh', 'build-dmg'),
    ]:
        script = root / path
        script.parent.mkdir(parents=True, exist_ok=True)
        # Record the nested release test call without recursing into this harness.
        script.write_text(f'#!/usr/bin/env bash\nexec release-fixture {event} "$@"\n')

    tools = work / 'bin'
    tools.mkdir()
    runner = tools / 'release-fixture'
    runner.write_text(dispatcher)
    runner.chmod(0o755)
    for tool in ('cargo', 'swift', 'hdiutil', 'codesign'):
        (tools / tool).symlink_to(runner.name)
    home = work / 'home'
    home.mkdir()
    log = work / 'events'
    # Keep Git's repository, index, config, and hooks isolated from the caller.
    inherited = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    env = dict(inherited, PATH=f'{tools}:{inherited["PATH"]}', HOME=str(home), TMPDIR=str(work),
               CCHOUSE_HOME=str(work / 'cchouse-home'), TEST_EVENTS=str(log),
               GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
               CARGO_ENCODED_RUSTFLAGS='ignored', RUSTFLAGS='ignored', CCH_NETHELPER='ignored',
               CARGO_PROFILE_RELEASE_STRIP='symbols', CARGO_TERM_COLOR='always', MACOSX_DEPLOYMENT_TARGET='15.0')
    env.pop('CCH_GATEWAY_LIB_DIR', None)
    subprocess.run(['git', 'init', '-q', '--template='], cwd=root, env=env, check=True)
    subprocess.run(['git', 'add', '.'], cwd=root, env=env, check=True)
    subprocess.run(['git', '-c', 'user.name=Release Fixture', '-c', 'user.email=fixture@example.invalid',
                    'commit', '-qm', 'Fixture checkout'], cwd=root, env=env, check=True)

    def run(version):
        log.write_text('')
        result = subprocess.run(['bash', scripts / 'release.sh', version, '--out', work / 'out'],
                                cwd=root, env=env, capture_output=True, text=True, timeout=15)
        return result, [json.loads(line) for line in log.read_text().splitlines()]

    result, events = run('v0.1.5')
    assert result.returncode == 1 and "has '0.1.6', expected '0.1.5'" in result.stderr, result.stderr
    assert not events, events
    dirty = root / 'untracked.txt'
    dirty.touch()
    result, events = run('v0.1.6')
    assert result.returncode == 1 and 'git worktree is dirty' in result.stderr, result.stderr
    assert not events, events
    dirty.unlink()

    assert not (root / 'rust/target/release').exists()
    result, events = run('v0.1.6')
    if result.returncode != 0:
        print(result.stdout, end='', flush=True)
        sys.stderr.write(result.stderr)
        sys.exit(f'release test: clean checkout should succeed (exit {result.returncode})')
    assert [event[:2] for event in events[:3]] == [['cargo', 'build'], ['cargo', 'test'], ['swift', 'test']], events
    steps = [event[0] for event in events]
    assert steps.count('release-tests') == 1 and steps.index('release-tests') < steps.index('build-app'), steps
    assert 'verified DMG' in result.stdout, result.stdout

print('release: Rust build and tests before Swift, app build, DMG verification, and early version and dirty-worktree guards passed')
PY
