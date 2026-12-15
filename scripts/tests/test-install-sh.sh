#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import sys
import tempfile
import time
import shutil
import socket

root = Path(sys.argv[1])
prompt = '是否将 ~/.local/bin 加入 ~/.zprofile，以便直接运行 cch？[Y/n]'
export = 'export PATH="$HOME/.local/bin:$PATH"'


def run_pipeline(script, environment, reply):
    child, terminal = pty.fork()
    if child == 0:
        os.execve('/bin/sh', ['/bin/sh', '-c', 'cat "$1" | /bin/bash', 'install-test', script], environment)
    output = bytearray()
    deadline = time.monotonic() + 15
    try:
        while select.select([terminal], [], [], max(0, deadline - time.monotonic()))[0]:
            try:
                data = os.read(terminal, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                data = b''
            if not data:
                break
            output.extend(data)
            if reply is not None and prompt.encode() in output:
                os.write(terminal, reply.encode() + b'\n')
                reply = None
        else:
            os.killpg(child, signal.SIGKILL)
            raise AssertionError(output.decode(errors='replace'))
    finally:
        os.close(terminal)
        _, status = os.waitpid(child, 0)
    return subprocess.CompletedProcess('install pipeline', os.waitstatus_to_exitcode(status),
                                       stderr=output.decode().replace('\r\n', '\n'))


tools = r'''#!/usr/bin/env python3
import hashlib, json, os, plistlib, re, shutil, sys
from pathlib import Path

name = Path(sys.argv[0]).name
args = sys.argv[1:]
if name == 'uname':
    print(os.environ.get('TEST_ARCH', 'arm64') if args == ['-m'] else 'Darwin')
elif name == 'sw_vers':
    print(os.environ.get('TEST_OS', '14.4.0'))
elif name == 'curl':
    url = args[-1]
    assert args[args.index('--proto') + 1] == args[args.index('--proto-redir') + 1] == '=https'
    assert '--tlsv1.2' in args, args
    if url != 'https://cchouse.app/api/release':
        assert args[args.index('--speed-limit') + 1] == '1024', args
        assert args[args.index('--speed-time') + 1] == '30', args
        assert args[args.index('--max-time') + 1] == '600', args
    with open(os.environ['TEST_EVENTS'], 'a') as log:
        log.write(url + '\n')
    dest = Path(args[args.index('--output') + 1])
    releases = 'https://github.com/nana-fox/cchouse/releases/'
    mirror_base = 'https://cchouse.app/downloads/releases'
    api_url = 'https://cchouse.app/api/release'
    digest = hashlib.sha256(b'isolated dmg fixture').hexdigest()
    if os.environ.get('TEST_BAD_HASH') == '1':
        digest = '0' * 64
    if url == api_url:
        if os.environ.get('TEST_API_FAIL') == '1':
            sys.exit(22)
        body = os.environ.get('TEST_API_BODY', '{"tag":"v0.1.2"}\n')
        dest.write_text(body)
    elif re.fullmatch(re.escape(mirror_base) + r'/(v[0-9][0-9A-Za-z.-]*)/SHA256SUMS', url):
        if os.environ.get('TEST_MIRROR_SLOW') == '1':
            sys.exit(28)
        if os.environ.get('TEST_MIRROR_FAIL') == '1' or os.environ.get('TEST_MIRROR_SUMS_FAIL') == '1':
            sys.exit(22)
        ver = url.rsplit('/', 2)[-2]
        default_sums = (f'HASH  cchouse-{ver}-arm64.dmg\n'
                        f'HASH  cchouse-base-{ver}-arm64.tar.zst\n')
        sums = os.environ.get('TEST_MIRROR_SUMS', default_sums)
        dest.write_text(sums.replace('UPPER', digest.upper()).replace('HASH', digest))
    elif re.fullmatch(re.escape(mirror_base) + r'/(v[0-9][0-9A-Za-z.-]*)/cchouse-\1-arm64\.dmg', url):
        if os.environ.get('TEST_MIRROR_SLOW') == '1':
            sys.exit(28)
        if os.environ.get('TEST_MIRROR_FAIL') == '1' or os.environ.get('TEST_MIRROR_DMG_FAIL') == '1':
            sys.exit(22)
        dest.write_bytes(b'isolated dmg fixture')
    elif url == releases + 'latest/download/SHA256SUMS':
        if os.environ.get('TEST_LATEST_FAIL') == '1':
            sys.exit(22)
        # HASH and UPPER expand to the fixture digest so cases can shape every other byte.
        sums = os.environ.get('TEST_LATEST_SUMS', 'HASH  cchouse-v0.1.2-arm64.dmg\n' +
                              'HASH  cchouse-base-v0.1.2-arm64.tar.zst\n')
        dest.write_text(sums.replace('UPPER', digest.upper()).replace('HASH', digest))
    elif re.fullmatch(re.escape(releases) + r'download/(v[0-9][0-9A-Za-z.-]*)/SHA256SUMS', url):
        if os.environ.get('TEST_GITHUB_SUMS_FAIL') == '1':
            sys.exit(22)
        ver = url.rsplit('/', 2)[-2]
        dest.write_text(f'{digest}  cchouse-{ver}-arm64.dmg\n' +
                        f'{digest}  cchouse-base-{ver}-arm64.tar.zst\n')
    elif re.fullmatch(re.escape(releases) + r'download/(v[0-9][0-9A-Za-z.-]*)/cchouse-\1-arm64\.dmg', url):
        if os.environ.get('TEST_GITHUB_DMG_FAIL') == '1':
            sys.exit(22)
        dest.write_bytes(b'isolated dmg fixture')
    else:
        sys.exit(1)
elif name == 'plutil':
    file = Path(args[-1])
    print(plistlib.loads(file.read_bytes())['CFBundleIdentifier'])
elif name == 'hdiutil':
    assert args[0] in ('attach', 'detach')
    with open(os.environ['TEST_EVENTS'], 'a') as log:
        log.write(args[0] + '\n')
    if os.environ.get('TEST_FAIL_MOUNT') == '1':
        sys.exit(1)
    if args[0] == 'attach':
        assert '-readonly' in args and '-noautoopen' in args
        volume = Path(args[args.index('-mountpoint') + 1])
        shutil.copytree(os.environ['TEST_BUNDLE'], volume / 'cchouse.app')
    elif args[0] == 'detach':
        if os.environ.get('TEST_DETACH_ALWAYS_FAIL') == '1':
            sys.exit(1)
        if os.environ.get('TEST_DETACH_NEEDS_FORCE') == '1' and '-force' not in args:
            sys.exit(1)
elif name == 'lsappinfo':
    assert args == ['find', 'bundleID=com.cchouse.app']
    if (os.environ.get('TEST_RUNNING_APP') == '1' or
        (os.environ.get('TEST_START_AFTER_STAGING') == '1' and Path(os.environ['TEST_EVENTS'] + '.staged').exists()) or
        (os.environ.get('TEST_START_AFTER_BACKUP') == '1' and
         list(Path(os.environ['TEST_APPLICATIONS']).glob('.cchouse-install.*/previous.app')))):
        print("ASN:fixture")
    else:
        sys.exit(1)
elif name == 'xcode-select':
    assert args == ['-p']
    sys.exit(1 if os.environ.get('TEST_NO_CLT') == '1' else 0)
elif name == 'xcrun':
    Path(os.environ["TEST_EVENTS"] + ".xcrun").touch()
    assert os.environ.get('TEST_NO_CLT') != '1', "invoked xcrun without CLT"
    if args == ['--find', 'stapler']:
        sys.exit(1 if os.environ.get('TEST_NO_STAPLER') == '1' else 0)
    assert args[:2] == ['stapler', 'validate'] and Path(args[-1]).read_bytes() == b'isolated dmg fixture'
    sys.exit(1 if os.environ.get('TEST_NOTARY_FAIL') == '1' else 0)
elif name == 'spctl':
    assert args[:6] == ['--assess', '--type', 'open', '--context', 'context:primary-signature', '--verbose=4']
    print('source=' + os.environ.get('TEST_GATEKEEPER_SOURCE', 'Notarized Developer ID'), file=sys.stderr)
    sys.exit(1 if os.environ.get('TEST_GATEKEEPER_DISABLED') == '1' else 0)
elif name == 'codesign':
    with open(os.environ['TEST_SIGN_CHECKS'], 'a') as log:
        log.write(json.dumps(args) + '\n')
    is_dmg = args[-1].endswith('.dmg')
    if args[:2] == ['--verify', '-R=anchor apple generic and notarized'] and is_dmg:
        sys.exit(0 if os.environ.get('TEST_CODESIGN_NOTARIZED') == '1' else 1)
    if args[:2] == ['--display', '--verbose=4']:
        if is_dmg:
            team = os.environ.get('TEST_DMG_TEAM', os.environ.get('TEST_TEAM', 'LTLULSL8A2'))
        else:
            team = os.environ.get('TEST_APP_TEAM', os.environ.get('TEST_TEAM', 'LTLULSL8A2'))
            if os.environ.get('TEST_BAD_COPY') == '1' and '.cchouse-install.' in args[-1]:
                team = 'XXXXXXXXXX'
        if team:
            print('TeamIdentifier=' + team, file=sys.stderr)
    elif len(args) > 1 and args[0] == '--verify' and args[1].startswith('-R='):
        if is_dmg:
            team = os.environ.get('TEST_DMG_TEAM', os.environ.get('TEST_TEAM', 'LTLULSL8A2'))
            assert 'anchor apple generic' in args[1]
            assert '1.2.840.113635.100.6.1.13' in args[1] and f'certificate leaf[subject.OU] = "{team}"' in args[1]
            if os.environ.get('TEST_DMG_UNTRUSTED_CERT') == '1' or os.environ.get('TEST_UNTRUSTED_CERT') == '1':
                sys.exit(1)
        else:
            team = os.environ.get('TEST_APP_TEAM', os.environ.get('TEST_TEAM', 'LTLULSL8A2'))
            assert 'anchor apple generic' in args[1] and 'identifier "com.cchouse.app"' in args[1]
            assert '1.2.840.113635.100.6.1.13' in args[1] and f'certificate leaf[subject.OU] = "{team}"' in args[1]
            if os.environ.get('TEST_APP_UNTRUSTED_CERT') == '1' or os.environ.get('TEST_UNTRUSTED_CERT') == '1':
                sys.exit(1)
    else:
        assert args[:3] == ['--verify', '--deep', '--strict']
elif name == 'ditto':
    shutil.copytree(*args)
    Path(os.environ['TEST_EVENTS'] + '.staged').touch()
elif name == 'mktemp':
    if args[-1].startswith(os.environ['TEST_APPLICATIONS'] + '/') and os.environ.get('TEST_DENY_SYSTEM') == '1':
        sys.exit(1)
    os.execv(os.environ['TEST_REAL_MKTEMP'], [name, *args])
elif name == 'open':
    assert Path(args[0]).is_dir()
    with open(os.environ['TEST_EVENTS'], 'a') as log:
        log.write('open\n')
    if os.environ.get('TEST_FAIL_OPEN') == '1':
        sys.exit(1)
else:
    sys.exit(1)
'''

with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory).resolve()
    binary_dir = temp / 'tools'
    binary_dir.mkdir()
    dispatcher = binary_dir / 'dispatch'
    dispatcher.write_text(tools)
    dispatcher.chmod(0o755)
    for tool in ('uname', 'sw_vers', 'curl', 'plutil', 'hdiutil', 'lsappinfo', 'xcode-select', 'xcrun', 'spctl', 'codesign', 'ditto', 'mktemp', 'open'):
        (binary_dir / tool).symlink_to(dispatcher)
    bundle = temp / 'fixture.app'
    cli = bundle / 'Contents/Resources/bin/cch'
    cli.parent.mkdir(parents=True)
    cli.write_text('#!/bin/sh\nexit 0\n')
    cli.chmod(0o755)
    (bundle / 'Contents/Info.plist').write_text('''<?xml version="1.0"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.cchouse.app</string></dict></plist>''')

    script = temp / 'install.sh'
    source = (root / 'install.sh').read_text()
    # The unauthenticated releases API allows 60 requests per hour per IP; shared exits hit it.
    assert 'api.github.com' not in source
    # Production install.sh must not allow redirecting SHA256SUMS + DMG away from official origins.
    assert 'CCHOUSE_DOWNLOAD_BASE' not in source
    assert source.count('applications=/Applications\n') == 1
    # Redirect the system target so this test never reaches the host's /Applications.
    source = source.replace('applications=/Applications\n', 'applications="$TEST_APPLICATIONS"\n')
    # Inject a concurrent writer at the last possible point before moving the old entry.
    move = 'unless (rename($name, $previous)) {'
    assert source.count(move) == 1
    script.write_text(source.replace(move, '''if (($ENV{TEST_RACING_LINK} // "") eq $name) {
    unlink($name) or die $!;
    open(my $foreign, ">", $name) or die $!;
    print {$foreign} "concurrent command\\n";
    close($foreign) or die $!;
}
''' + move))

    def run(case, *, reply=None, profile=None, profile_mode=0o640, path_present=False, cli_args=(), **overrides):
        path = temp / case
        home, applications = path / 'home', path / 'Applications'
        home.mkdir(parents=True)
        applications.mkdir()
        log = path / 'events'
        log.touch()
        signing_log = path / 'signing'
        environment = dict(os.environ, HOME=str(home), TEST_APPLICATIONS=str(applications),
                           TEST_REAL_MKTEMP='/usr/bin/mktemp', TEST_EVENTS=str(log), TEST_BUNDLE=str(bundle),
                           TEST_SIGN_CHECKS=str(signing_log), TMPDIR=str(path), PATH=f'{binary_dir}:{os.environ["PATH"]}',
                           CCHOUSE_VERSION='v0.1.1', CCH_EXPECTED_TEAM_ID='', CCH_ALLOW_ADHOC='')
        environment.pop('BASH_ENV', None)
        environment.pop('CCHOUSE_HOME', None)
        environment.pop('CCHOUSE_DOWNLOAD_BASE', None)
        if path_present:
            environment['PATH'] = f'{home}/.local/bin:' + environment['PATH']
        if isinstance(profile, Path):
            (home / '.zprofile').symlink_to(profile)
        elif profile is not None:
            (home / '.zprofile').write_bytes(profile)
            (home / '.zprofile').chmod(profile_mode)
        if case in ('foreign cch', 'foreign cch in pipeline'):
            bin_path = home / '.local/bin'
            bin_path.mkdir(parents=True)
            (bin_path / 'cch').write_text('preserve this command\n')
        if case in ('current cch', 'managed cch', 'foreign cch symlink', 'racing cch',
                    'foreign cch-claude', 'foreign cch-claude symlink', 'racing cch-claude'):
            bin_path = home / '.local/bin'
            bin_path.mkdir(parents=True)
            suffix = 'elsewhere' if case == 'foreign cch symlink' else 'cchouse.app/Contents/Resources/bin/cch'
            (bin_path / 'cch').symlink_to(applications / suffix)
            if case == 'foreign cch-claude':
                (bin_path / 'cch-claude').write_text('preserve the companion\n')
            elif case == 'foreign cch-claude symlink':
                (bin_path / 'cch-claude').symlink_to(applications / 'elsewhere')
            elif case == 'racing cch-claude':
                (bin_path / 'cch-claude').symlink_to(applications / suffix)
        if case in ('symlink local', 'symlink bin', 'symlink home', 'symlink home profile'):
            outside = path / 'outside'
            outside.mkdir()
            if case == 'symlink local':
                (home / '.local').symlink_to(outside, target_is_directory=True)
            elif case == 'symlink bin':
                (home / '.local').mkdir()
                (home / '.local/bin').symlink_to(outside, target_is_directory=True)
            else:
                alternate = path / 'linked-home'
                alternate.symlink_to(home, target_is_directory=True)
                environment['HOME'] = str(alternate)
        if case == 'foreign app':
            (applications / 'cchouse.app').write_text('preserve this file\n')
        unwritable_app = None
        if case in ('running app', 'app started during staging', 'app started after backup', 'normal replacement',
                    'live control socket', 'unwritable existing app', 'unwritable existing app deny system'):
            previous = applications / 'cchouse.app'
            shutil.copytree(bundle, previous)
            (previous / 'old-version').write_text('previous bundle\n')
            if case == 'unwritable existing app':
                previous.chmod(0o555)
                unwritable_app = previous
        environment.update(overrides)
        lock = None
        try:
            if case == 'locked bin':
                bin_path = home / '.local/bin'
                bin_path.mkdir(parents=True)
                lock = os.open(bin_path, os.O_RDONLY | os.O_DIRECTORY)
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if reply is not None:
                result = run_pipeline(script, environment, reply)
            else:
                result = subprocess.run(['/bin/sh', script, *cli_args], env=environment, capture_output=True,
                                        stdin=subprocess.DEVNULL, start_new_session=True,
                                        encoding='utf-8', timeout=15)
        finally:
            if lock is not None:
                os.close(lock)
            if unwritable_app is not None:
                unwritable_app.chmod(0o755)
        events = log.read_text().splitlines()
        assert not [event for event in events if 'api.github.com' in event], (case, events)
        if overrides.get('TEST_NO_CLT') == '1' or '--allow-adhoc' in cli_args:
            assert not (path / 'events.xcrun').exists(), (case, "unexpected xcrun")
        assert not list(path.glob('cchouse-install.*')), result.stderr
        stages = list(applications.glob('.cchouse-install.*'))
        if case == 'app started after backup':
            assert len(stages) == 1 and (stages[0] / 'previous.app/old-version').is_file(), result.stderr
        else:
            assert not stages, result.stderr
        assert not list(home.glob('.cch-zprofile.*')), result.stderr
        if signing_log.exists():
            result.sign_checks = [json.loads(line) for line in signing_log.read_text().splitlines()]
        return result, home, applications, events

    for case, overrides in [('wrong architecture', {'TEST_ARCH': 'x86_64'}), ('old system', {'TEST_OS': '13.6'})]:
        res, _, _, events = run(case, **overrides)
        assert res.returncode and not events
    res, home, system, events = run('bad hash', TEST_BAD_HASH='1')
    assert res.returncode and 'SHA-256 不匹配' in res.stderr and 'attach' not in events
    assert not list(system.iterdir()) and not (home / 'Applications').exists()
    res, _, system, events = run('missing stapled ticket', TEST_NOTARY_FAIL='1')
    assert res.returncode and '公证' in res.stderr and 'attach' not in events, res
    assert not list(system.iterdir())
    for case, config in (
        ('running app', {'TEST_RUNNING_APP': '1'}),
        ('app started during staging', {'TEST_START_AFTER_STAGING': '1'}),
    ):
        res, _, system, events = run(case, **config)
        assert res.returncode and '⌘Q' in res.stderr and 'open' not in events, res
        assert (system / 'cchouse.app/old-version').read_text() == 'previous bundle\n'
    with tempfile.TemporaryDirectory(prefix='cch-installer-sock-', dir='/tmp') as root:
        run_dir = Path(root) / 'run'
        run_dir.mkdir()
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(run_dir / 'control.sock'))
            server.listen()
            res, _, system, events = run('live control socket', CCHOUSE_HOME=root)
        assert res.returncode and '⌘Q' in res.stderr and 'open' not in events, res
        assert (system / 'cchouse.app/old-version').is_file()
    res, _, _, events = run('app started after backup', TEST_START_AFTER_BACKUP='1')
    assert res.returncode and '⌘Q' in res.stderr and 'open' not in events, res
    res, _, system, events = run('normal replacement')
    assert res.returncode == 0 and events[-1] == 'open', res
    assert (system / 'cchouse.app/Contents/Resources/bin/cch').is_file()
    assert not (system / 'cchouse.app/old-version').exists()
    res, _, _, events = run('stock macOS without CLT', TEST_NO_CLT='1')
    assert res.returncode == 0 and 'attach' in events, res
    res, _, _, events = run('stock macOS Gatekeeper', TEST_NO_STAPLER='1')
    assert res.returncode == 0 and 'attach' in events, res
    res, _, _, events = run('Gatekeeper disabled with notarized DMG', TEST_NO_STAPLER='1',
                            TEST_GATEKEEPER_DISABLED='1', TEST_GATEKEEPER_SOURCE='override=security disabled',
                            TEST_CODESIGN_NOTARIZED='1')
    assert res.returncode == 0 and 'attach' in events, res
    res, _, _, events = run('Gatekeeper not a positive verdict', TEST_NO_STAPLER='1',
                            TEST_GATEKEEPER_SOURCE='override=security disabled', TEST_CODESIGN_NOTARIZED='1')
    assert res.returncode == 0 and 'attach' in events, res
    res, _, system, events = run('Gatekeeper without notarization', TEST_NO_STAPLER='1', TEST_GATEKEEPER_SOURCE='Developer ID')
    assert res.returncode and '公证' in res.stderr and 'attach' not in events, res
    res, _, system, events = run('failed mount', TEST_FAIL_MOUNT='1')
    assert res.returncode and '无法挂载安装镜像' in res.stderr and events[-2:] == ['attach', 'detach']
    assert not list(system.iterdir())

    # DMG signature Team ID / certificate checks MUST reject before mounting (hdiutil attach).
    for case, config in [
        ('wrong team', {'TEST_TEAM': 'XXXXXXXXXX'}),
        ('no team', {'TEST_TEAM': ''}),
        ('ad-hoc without opt-in', {'TEST_TEAM': 'not set'}),
        ('ambient adhoc env cannot bypass', {'TEST_TEAM': 'not set', 'CCH_ALLOW_ADHOC': '1', 'TEST_NOTARY_FAIL': '1'}),
        ('non-literal opt-in', {'TEST_TEAM': 'not set', 'CCH_ALLOW_ADHOC': 'true'}),
        ('invalid certificate', {'TEST_UNTRUSTED_CERT': '1'}),
    ]:
        res, _, system, events = run(case, **config)
        assert res.returncode and ('签名团队 ID' in res.stderr or 'Developer ID' in res.stderr or '公证' in res.stderr), (case, res.stderr)
        assert 'attach' not in events and not list(system.iterdir()), (case, events, res.stderr)

    # App-level signature verification after mounting still catches tampered bundles and detaches cleanly.
    for case, config in [
        ('app wrong team', {'TEST_APP_TEAM': 'XXXXXXXXXX'}),
        ('staged team mismatch', {'TEST_BAD_COPY': '1'}),
        ('app invalid certificate', {'TEST_APP_UNTRUSTED_CERT': '1'}),
    ]:
        res, _, system, events = run(case, **config)
        assert res.returncode and ('签名团队 ID' in res.stderr or 'Developer ID' in res.stderr), (case, res.stderr)
        assert events[-1] == 'detach' and not list(system.iterdir())

    res, _, _, events = run('unknown cli arg', cli_args=('--bogus',))
    assert res.returncode and '不支持的参数' in res.stderr and not events, (res.stderr, events)
    res, _, _, events = run('invalid expected team', CCH_EXPECTED_TEAM_ID='not a team')
    assert res.returncode and not events
    res, _, _, events = run('custom team', CCH_EXPECTED_TEAM_ID='ABCDEFGHIJ', TEST_TEAM='ABCDEFGHIJ')
    assert res.returncode == 0 and events[-1] == 'open', res.stderr
    res, _, _, events = run('ambient adhoc env ignored on official dmg', CCH_ALLOW_ADHOC='1')
    assert res.returncode == 0 and '已忽略环境变量 CCH_ALLOW_ADHOC' in res.stderr and events[-1] == 'open', res.stderr
    assert any(args[-1].endswith('.dmg') and args[:2] == ['--display', '--verbose=4'] for args in res.sign_checks), res.sign_checks
    res, _, _, events = run('ad-hoc explicit flag', cli_args=('--allow-adhoc',), TEST_TEAM='not set', TEST_NOTARY_FAIL='1')
    assert res.returncode == 0 and '警告：已启用 --allow-adhoc' in res.stderr and events[-1] == 'open', res.stderr
    assert len(res.sign_checks) == 2 and all(args[:3] == ['--verify', '--deep', '--strict'] for args in res.sign_checks)

    releases = 'https://github.com/nana-fox/cchouse/releases/'
    mirror = 'https://cchouse.app/downloads/releases'
    api_release = 'https://cchouse.app/api/release'
    latest_sums = releases + 'latest/download/SHA256SUMS'

    # Primary mirror succeeds for explicit version without touching GitHub.
    res, _, _, events = run('explicit version', CCHOUSE_VERSION='v0.1.1')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:2] == [f'{mirror}/v0.1.1/SHA256SUMS',
                          f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg'], events
    assert not any('github.com' in event for event in events), events

    # Environment override CCHOUSE_DOWNLOAD_BASE must be ignored (only official origins are allowed).
    res, _, _, events = run('ignore download base env', CCHOUSE_VERSION='v0.1.1',
                            CCHOUSE_DOWNLOAD_BASE='https://evil.example/releases')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:2] == [f'{mirror}/v0.1.1/SHA256SUMS',
                          f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg'], events
    assert not any('evil.example' in event for event in events), events

    # Reject invalid explicit CCHOUSE_VERSION before any network request.
    for case, bad_ver in (
        ('two-part explicit version', 'v0.1'),
        ('path traversal explicit version', '../v0.1.1'),
        ('underscore explicit version', 'v0.1.1_x'),
        ('shell metachar explicit version', 'v0.1.1;id'),
    ):
        res, _, _, events = run(case, CCHOUSE_VERSION=bad_ver)
        assert res.returncode and '发布版本格式无效' in res.stderr and not events, (case, res.stderr, events)

    # Mirror failures fall back to GitHub Releases seamlessly (sums-only, dmg-only, and full mirror outage).
    res, _, _, events = run('mirror sums fallback', CCHOUSE_VERSION='v0.1.1', TEST_MIRROR_SUMS_FAIL='1')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:3] == [
        f'{mirror}/v0.1.1/SHA256SUMS',
        releases + 'download/v0.1.1/SHA256SUMS',
        f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg',
    ], events

    res, _, _, events = run('mirror dmg fallback', CCHOUSE_VERSION='v0.1.1', TEST_MIRROR_DMG_FAIL='1')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:3] == [
        f'{mirror}/v0.1.1/SHA256SUMS',
        f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg',
        releases + 'download/v0.1.1/cchouse-v0.1.1-arm64.dmg',
    ], events

    res, _, _, events = run('full mirror fallback', CCHOUSE_VERSION='v0.1.1', TEST_MIRROR_FAIL='1')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:4] == [
        f'{mirror}/v0.1.1/SHA256SUMS',
        releases + 'download/v0.1.1/SHA256SUMS',
        f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg',
        releases + 'download/v0.1.1/cchouse-v0.1.1-arm64.dmg',
    ], events

    res, _, system, events = run('both sums unreachable', CCHOUSE_VERSION='v0.1.1',
                                 TEST_MIRROR_SUMS_FAIL='1', TEST_GITHUB_SUMS_FAIL='1')
    assert res.returncode and '无法下载 SHA256SUMS' in res.stderr and not list(system.iterdir()), res.stderr
    res, _, system, events = run('both dmg unreachable', CCHOUSE_VERSION='v0.1.1',
                                 TEST_MIRROR_DMG_FAIL='1', TEST_GITHUB_DMG_FAIL='1')
    assert res.returncode and '无法下载安装镜像' in res.stderr and not list(system.iterdir()), res.stderr

    # Latest via primary mirror API + mirror assets (zero GitHub hits).
    for case, version in (('latest', ''), ('literal latest', 'latest')):
        res, home, system, events = run(case, CCHOUSE_VERSION=version)
        assert res.returncode == 0 and 'cchouse v0.1.2 已安装' in res.stdout, res.stderr
        assert events[:3] == [
            api_release,
            f'{mirror}/v0.1.2/SHA256SUMS',
            f'{mirror}/v0.1.2/cchouse-v0.1.2-arm64.dmg',
        ], events
        assert not any('github.com' in event for event in events), events
        assert events[-3:] == ['attach', 'detach', 'open']

    res, _, _, events = run('latest api prerelease', CCHOUSE_VERSION='',
                            TEST_API_BODY='{"tag":"v1.0.0-rc.1","version":"1.0.0-rc.1"}\n')
    assert res.returncode == 0 and 'cchouse v1.0.0-rc.1 已安装' in res.stdout, res.stderr
    assert events[:3] == [
        api_release,
        f'{mirror}/v1.0.0-rc.1/SHA256SUMS',
        f'{mirror}/v1.0.0-rc.1/cchouse-v1.0.0-rc.1-arm64.dmg',
    ], events

    # Latest fallback when /api/release fails: GitHub latest SHA256SUMS names version and hash,
    # DMG still prefers mirror and falls back to GitHub on mirror outage.
    res, _, _, events = run('latest api fail mirror dmg ok', CCHOUSE_VERSION='', TEST_API_FAIL='1')
    assert res.returncode == 0 and 'cchouse v0.1.2 已安装' in res.stdout, res.stderr
    assert events[:3] == [api_release, latest_sums, f'{mirror}/v0.1.2/cchouse-v0.1.2-arm64.dmg'], events
    assert sum(event.endswith('/SHA256SUMS') for event in events) == 1, events

    for case, sums, version in (
        ('latest binary-mode entry', 'UPPER *cchouse-v0.1.3-arm64.dmg\n', 'v0.1.3'),
        ('latest prerelease entry', 'HASH  cchouse-v1.0.0-rc.1-arm64.dmg\nHASH  SHA256SUMS.sig\n', 'v1.0.0-rc.1'),
    ):
        res, _, _, events = run(case, CCHOUSE_VERSION='', TEST_API_FAIL='1', TEST_MIRROR_FAIL='1', TEST_LATEST_SUMS=sums)
        assert res.returncode == 0 and f'cchouse {version} 已安装' in res.stdout, (case, res.stderr)
        assert events[:4] == [
            api_release,
            latest_sums,
            f'{mirror}/{version}/cchouse-{version}-arm64.dmg',
            f'{releases}download/{version}/cchouse-{version}-arm64.dmg',
        ], events

    # Illegal or non-strict-JSON /api/release payloads must be rejected (never used in URLs) and fall back to GitHub.
    for case, bad_api_body in (
        ('api traversal tag', '{"tag":"../v0.1.2"}'),
        ('api two-part tag', '{"tag":"v0.1"}'),
        ('api missing v prefix', '{"tag":"0.1.2"}'),
        ('api underscore tag', '{"tag":"v0.1.2_x"}'),
        ('api newline tag', '{"tag":"v0.1.2\\nv0.1.3"}'),
        ('api trailing newline tag', '{"tag":"v0.1.2\\n"}'),
        ('api unicode newline tag', '{"tag":"v0.1.9\\u000a"}'),
        ('api number tag', '{"tag":123}'),
        ('api bool tag', '{"tag":true}'),
        ('api null tag', '{"tag":null}'),
        ('api nested tag only', '{"nested":{"tag":"v0.1.9"}}'),
        ('api openstep plist', '{ tag = "v0.1.9"; }'),
        ('api trailing comma json', '{"tag":"v0.1.9",}'),
        ('api single quote pseudo json', "{'tag':'v0.1.9'}"),
        ('api comment json', '{/* comment */ "tag":"v0.1.9"}'),
        ('api trailing garbage json', '{"tag":"v0.1.9"} extra'),
        ('api json array', '["v0.1.9"]'),
        ('api json bare string', '"v0.1.9"'),
        ('api html page', '<html><body>502 Bad Gateway</body></html>'),
        ('api xml plist', '<?xml version="1.0"?><plist version="1.0"><dict><key>tag</key><string>v0.1.9</string></dict></plist>'),
        ('api malformed json', '{bad json'),
        ('api empty body', ''),
    ):
        res, _, _, events = run(case, CCHOUSE_VERSION='', TEST_API_BODY=bad_api_body, TEST_MIRROR_FAIL='1')
        assert res.returncode == 0 and 'cchouse v0.1.2 已安装' in res.stdout, (case, res.stderr)
        assert events[:2] == [api_release, latest_sums], (case, events)
        assert not any('v0.1.9' in event or '..' in event for event in events), (case, events)

    res, _, system, events = run('api invalid tag and github down', CCHOUSE_VERSION='',
                                 TEST_API_BODY='{"tag":"../evil"}', TEST_LATEST_FAIL='1')
    assert res.returncode and 'SHA256SUMS' in res.stderr and events == [api_release, latest_sums], (res.stderr, events)
    assert not list(system.iterdir())

    res, _, system, events = run('latest bad hash', CCHOUSE_VERSION='', TEST_BAD_HASH='1')
    assert res.returncode and 'SHA-256 不匹配' in res.stderr and 'attach' not in events, res.stderr
    assert not list(system.iterdir())
    res, _, system, events = run('latest unreachable', CCHOUSE_VERSION='', TEST_API_FAIL='1', TEST_LATEST_FAIL='1')
    assert res.returncode and 'SHA256SUMS' in res.stderr and events == [api_release, latest_sums], (res.stderr, events)
    for case, sums in (
        ('empty list', ''),
        ('no dmg', 'HASH  cchouse-base-v0.1.2-arm64.tar.zst\n'),
        ('two dmgs', 'HASH  cchouse-v0.1.2-arm64.dmg\nHASH  cchouse-v0.1.3-arm64.dmg\n'),
        ('repeated dmg', 'HASH  cchouse-v0.1.2-arm64.dmg\nHASH  cchouse-v0.1.2-arm64.dmg\n'),
        ('short hash', 'HASH  cchouse-v0.1.2-arm64.dmg\n'.replace('HASH', '0' * 63)),
        ('non-hex hash', 'HASH  cchouse-v0.1.2-arm64.dmg\n'.replace('HASH', 'g' * 64)),
        ('extra field', 'HASH  cchouse-v0.1.2-arm64.dmg trailing\n'),
        ('two-part version', 'HASH  cchouse-v0.1-arm64.dmg\n'),
        ('letter version', 'HASH  cchouse-vX.Y.Z-arm64.dmg\n'),
        ('underscore version', 'HASH  cchouse-v0.1.2_x-arm64.dmg\n'),
        ('path in version', 'HASH  cchouse-v0.1.2/../v0.1.3-arm64.dmg\n'),
        ('valid beside malformed', 'HASH  cchouse-v0.1.2-arm64.dmg\nHASH  cchouse-v0.1-arm64.dmg\n'),
    ):
        res, home, system, events = run(f'latest {case}', CCHOUSE_VERSION='', TEST_API_FAIL='1', TEST_LATEST_SUMS=sums)
        assert res.returncode and '缺少唯一有效的 DMG' in res.stderr, (case, res.stderr)
        assert events == [api_release, latest_sums], (case, events)
        assert not list(system.iterdir()) and not (home / 'Applications').exists()

    # Also verify malformed mirror SHA256SUMS is rejected without attaching or installing.
    res, home, system, events = run('mirror malformed sums', CCHOUSE_VERSION='',
                                    TEST_MIRROR_SUMS='HASH  cchouse-v0.1.3-arm64.dmg\n')
    assert res.returncode and '缺少唯一有效的 DMG' in res.stderr, res.stderr
    assert events == [api_release, f'{mirror}/v0.1.2/SHA256SUMS'], events
    assert not list(system.iterdir()) and not (home / 'Applications').exists()

    res, home, system, events = run('latest links', CCHOUSE_VERSION='')
    assert res.returncode == 0, res.stderr
    assert (home / '.local/bin/cch').resolve() == (system / 'cchouse.app/Contents/Resources/bin/cch').resolve(), res.stderr
    assert (home / '.local/bin/cch-claude').readlink() == system / 'cchouse.app/Contents/Resources/bin/cch'
    assert prompt not in res.stderr and res.stderr.splitlines()[-1].endswith(export)
    assert not (home / '.zprofile').exists()

    res, home, _, events = run('accept default in pipeline', reply='')
    assert res.returncode == 0 and prompt in res.stderr and events[-1] == 'open', res.stderr
    assert export not in res.stderr and (home / '.zprofile').read_bytes() == (export + '\n').encode(), res.stderr
    assert (home / '.zprofile').stat().st_mode & 0o777 == 0o600

    for label, reply in (('lowercase', 'y'), ('uppercase', 'Y')):
        initial = b'# my zsh settings'
        res, home, _, _ = run(f'accept {label} in pipeline', reply=reply, profile=initial)
        assert res.returncode == 0 and prompt in res.stderr and export not in res.stderr, res.stderr
        assert (home / '.zprofile').read_bytes() == initial + ('\n' + export + '\n').encode()
        assert (home / '.zprofile').stat().st_mode & 0o777 == 0o640

    previous = ('# my zsh settings\n' + export + '\n').encode()
    res, home, _, _ = run('already configured profile', reply='', profile=previous)
    assert res.returncode == 0 and prompt in res.stderr and export not in res.stderr, res.stderr
    assert (home / '.zprofile').read_bytes() == previous

    res, home, _, events = run('decline in pipeline', reply='n', profile=b'# keep me')
    assert res.returncode == 0 and prompt in res.stderr and events[-1] == 'open', res.stderr
    assert res.stderr.splitlines()[-1].endswith(export)
    assert (home / '.zprofile').read_bytes() == b'# keep me'

    outside = temp / 'other-profile'
    outside.write_bytes(b'# keep me')
    res, home, _, _ = run('refuse symlink profile', reply='y', profile=outside)
    assert res.returncode == 0 and '无法安全更新 ~/.zprofile' in res.stderr, res.stderr
    assert res.stderr.splitlines()[-1].endswith(export)
    assert (home / '.zprofile').is_symlink() and outside.read_bytes() == b'# keep me'

    res, home, _, _ = run('path already present', path_present=True, reply='n')
    assert res.returncode == 0 and prompt not in res.stderr and export not in res.stderr, res.stderr
    assert not (home / '.zprofile').exists()

    res, _, _, _ = run('app open failure', TEST_FAIL_OPEN='1')
    assert res.returncode == 1 and '无法自动打开 App' in res.stderr, res.stderr
    assert res.stderr.splitlines()[-1].endswith(export)

    res, _, _, events = run('slow mirror timeout fallback', CCHOUSE_VERSION='v0.1.1', TEST_MIRROR_SLOW='1')
    assert res.returncode == 0 and 'cchouse v0.1.1 已安装' in res.stdout, res.stderr
    assert events[:4] == [
        f'{mirror}/v0.1.1/SHA256SUMS',
        releases + 'download/v0.1.1/SHA256SUMS',
        f'{mirror}/v0.1.1/cchouse-v0.1.1-arm64.dmg',
        releases + 'download/v0.1.1/cchouse-v0.1.1-arm64.dmg',
    ], events

    res, _, system, events = run('detach needs force', TEST_DETACH_NEEDS_FORCE='1')
    assert res.returncode == 0 and (system / 'cchouse.app/Contents/Resources/bin/cch').is_file() and events[-1] == 'open', (res, events)
    assert events.count('detach') == 2, events

    res, _, system, events = run('detach always fails non-fatal', TEST_DETACH_ALWAYS_FAIL='1')
    assert res.returncode == 0 and (system / 'cchouse.app/Contents/Resources/bin/cch').is_file() and 'open' in events, (res, events)
    assert events[-4:] == ['detach', 'detach', 'open', 'detach'], events
    assert '未能自动卸载安装镜像' in res.stderr, res.stderr

    res, home, system, events = run('fallback', TEST_DENY_SYSTEM='1', CCHOUSE_VERSION='0.1.1')
    assert res.returncode == 0, res.stderr
    assert not list(system.iterdir()) and events[-2:] == ['detach', 'open']
    assert (home / '.local/bin/cch').resolve() == (home / 'Applications/cchouse.app/Contents/Resources/bin/cch').resolve()

    # Unwritable existing /Applications/cchouse.app must fail clearly rather than installing a second copy in ~/Applications.
    for case, overrides in (
        ('unwritable existing app', {}),
        ('unwritable existing app deny system', {'TEST_DENY_SYSTEM': '1'}),
    ):
        res, home, system, events = run(case, **overrides)
        assert res.returncode != 0 and '不可写' in res.stderr and '双份' in res.stderr, (case, res.stderr)
        assert not (home / 'Applications/cchouse.app').exists(), (case, list((home / 'Applications').glob('*')) if (home / 'Applications').exists() else [])
        assert (system / 'cchouse.app/old-version').is_file()
        assert events[-1] == 'detach', events

    res, home, system, events = run('locked bin', reply='y', profile=b'# keep me')
    assert res.returncode == 0 and '未能安装' in res.stderr and events[-1] == 'open', res.stderr
    assert (system / 'cchouse.app/Contents/Resources/bin/cch').is_file()
    assert not (home / '.local/bin/cch').exists()
    assert prompt not in res.stderr and export not in res.stderr, res.stderr
    assert (home / '.zprofile').read_bytes() == b'# keep me'

    res, home, system, events = run('current cch', reply='n')
    assert res.returncode == 0 and events[-1] == 'open', res.stderr
    assert prompt in res.stderr and res.stderr.splitlines()[-1].endswith(export)
    assert (home / '.local/bin/cch').readlink() == system / 'cchouse.app/Contents/Resources/bin/cch'
    assert (home / '.local/bin/cch-claude').readlink() == (home / '.local/bin/cch').readlink()
    assert (home / '.local/bin/cch').is_file() and not (home / '.zprofile').exists()

    res, home, system, events = run('foreign cch')
    assert res.returncode == 0 and '已保留现有' in res.stderr and events[-1] == 'open', res.stderr
    assert (system / 'cchouse.app/Contents/Resources/bin/cch').is_file()
    assert export not in res.stderr, res.stderr
    assert not (home / '.zprofile').exists()
    assert (home / '.local/bin/cch').read_text() == 'preserve this command\n'
    res, home, _, events = run('foreign cch in pipeline', reply='', profile=b'# keep me')
    assert res.returncode == 0 and events[-1] == 'open', res.stderr
    assert prompt not in res.stderr and export not in res.stderr, res.stderr
    assert (home / '.zprofile').read_bytes() == b'# keep me'
    assert (home / '.local/bin/cch').read_text() == 'preserve this command\n'
    res, home, system, _ = run('foreign cch symlink')
    assert res.returncode == 0 and '已保留现有' in res.stderr, res.stderr
    assert (home / '.local/bin/cch').readlink() == system / 'elsewhere'
    res, home, _, _ = run('managed cch', TEST_DENY_SYSTEM='1')
    assert res.returncode == 0, res.stderr
    assert (home / '.local/bin/cch').readlink() == home / 'Applications/cchouse.app/Contents/Resources/bin/cch'
    assert (home / '.local/bin/cch-claude').readlink() == (home / '.local/bin/cch').readlink()
    for kind in ('foreign cch-claude', 'foreign cch-claude symlink'):
        res, home, system, _ = run(kind, TEST_DENY_SYSTEM='1')
        assert res.returncode == 0 and '已保留现有' in res.stderr, res.stderr
        assert (home / '.local/bin/cch').readlink() == system / 'cchouse.app/Contents/Resources/bin/cch'
        companion = home / '.local/bin/cch-claude'
        if kind.endswith('symlink'):
            assert companion.readlink() == system / 'elsewhere'
        else:
            assert companion.read_text() == 'preserve the companion\n'
    res, home, _, _ = run('racing cch', TEST_DENY_SYSTEM='1', TEST_RACING_LINK='cch')
    assert res.returncode == 0 and '已保留现有' in res.stderr, res.stderr
    assert (home / '.local/bin/cch').read_text() == 'concurrent command\n'
    assert not (home / '.local/bin/cch-claude').is_symlink()
    assert not list((home / '.local/bin').glob('.cch-link.*'))
    res, home, system, _ = run('racing cch-claude', TEST_DENY_SYSTEM='1', TEST_RACING_LINK='cch-claude')
    assert res.returncode == 0 and '已保留现有' in res.stderr, res.stderr
    assert (home / '.local/bin/cch').readlink() == system / 'cchouse.app/Contents/Resources/bin/cch'
    assert (home / '.local/bin/cch-claude').read_text() == 'concurrent command\n'
    assert not list((home / '.local/bin').glob('.cch-link.*'))
    for case in ('symlink local', 'symlink bin'):
        res, home, system, events = run(case)
        assert res.returncode == 0 and '父目录链' in res.stderr and events[-1] == 'open', (case, res.stderr)
        assert (system / 'cchouse.app/Contents/Resources/bin/cch').is_file()
        assert export not in res.stderr and not (home / '.zprofile').exists(), (case, res.stderr)
        assert not list((home.parent / 'outside').iterdir())
        assert not (home / '.local/bin/cch').exists()

    # Symlinked $HOME resolves $HOME first, then enforces O_NOFOLLOW on .local/bin and .zprofile.
    res, home, system, events = run('symlink home')
    assert res.returncode == 0 and '父目录链' not in res.stderr and events[-1] == 'open', res.stderr
    assert (home / '.local/bin/cch').resolve() == (system / 'cchouse.app/Contents/Resources/bin/cch').resolve()
    assert (home / '.local/bin/cch-claude').readlink() == system / 'cchouse.app/Contents/Resources/bin/cch'
    res, home, system, events = run('symlink home profile', reply='y')
    assert res.returncode == 0 and prompt in res.stderr and events[-1] == 'open', res.stderr
    assert (home / '.zprofile').read_bytes() == (export + '\n').encode(), res.stderr
    res, _, system, events = run('foreign app')
    assert res.returncode != 0 and events[-1] == 'detach'
    assert (system / 'cchouse.app').read_text() == 'preserve this file\n'
print('install.sh: platform, checksum, signing team, safe CLI install, and interactive/non-interactive PATH cases passed')
PY
