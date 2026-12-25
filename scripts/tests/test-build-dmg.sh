#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
dispatcher = r'''#!/usr/bin/env python3
import json, os, shutil, sys
from pathlib import Path

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['TEST_EVENTS'], 'a') as events:
    events.write(json.dumps([tool, *args]) + '\n')
if tool == 'uname':
    print('Darwin')
elif tool == 'lipo':
    print('arm64')
elif tool == 'ditto':
    shutil.copytree(*args, symlinks=True)
    if os.environ.get('TEST_LEAK_AFTER_COPY') == '1':
        (Path(args[1]) / 'Contents/Resources/copy-note.txt').write_text('/Users/' + 'bundle-fixture/private')
elif tool == 'hdiutil' and args[0] == 'create':
    payload = Path(args[args.index('-srcfolder') + 1])
    assert (payload / 'Applications').readlink() == Path('/Applications')
    for file in ('LICENSE', 'THIRD_PARTY_NOTICES.md'):
        assert (payload / file).read_bytes() == (Path(os.environ['TEST_ROOT']) / file).read_bytes()
    Path(args[-1]).write_bytes(b'test disk image')
elif tool == 'codesign':
    if args[:1] == ['--force']:
        assert '--deep' not in args, f'forbidden --deep signing: {args}'
    elif args[:1] == ['-dv']:
        print('CodeDirectory v=20400 size=512 flags=0x2(adhoc) hashes=10+2 location=embedded', file=sys.stderr)
        print('Signature=adhoc', file=sys.stderr)
        print('TeamIdentifier=not set', file=sys.stderr)
    elif len(args) > 1 and args[1].startswith('-R='):
        assert 'anchor apple generic' in args[1] and '1.2.840.113635.100.6.1.13' in args[1]
        assert 'identifier "com.cchouse.app"' in args[1] and 'subject.OU] = "LTLULSL8A2"' in args[1]
        if os.environ.get('TEST_DENY_CERT') == '1':
            sys.exit(1)
'''

with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    root = temp / 'repo'
    (root / 'scripts').mkdir(parents=True)
    for name in ('scripts/build-dmg.sh', 'scripts/dmg-package.sh', 'scripts/privacy-audit.sh', 'scripts/privacy-audit.py',
                 'LICENSE', 'THIRD_PARTY_NOTICES.md'):
        shutil.copy2(source / name, root / name)
    subprocess.run(['git', 'init', '-q', root], check=True)
    tools = temp / 'tools'
    tools.mkdir()
    runner = tools / 'dispatch'
    runner.write_text(dispatcher)
    runner.chmod(0o755)
    for tool in ('uname', 'lipo', 'ditto', 'hdiutil', 'xcrun', 'codesign', 'spctl'):
        (tools / tool).symlink_to(runner)
    app = temp / 'cchouse.app'
    macho_stub = bytes.fromhex('cffaedfe') + b'\0' * 12
    paths = [
        'Contents/MacOS/cchouse',
        *[f'Contents/Resources/bin/{name}' for name in ('cch', 'cch-nethelper', 'xray')],
        'Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate',
        'Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle',
        'Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater',
    ]
    for path in paths:
        binary = app / path
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_bytes(macho_stub)
    sparkle_root = app / 'Contents/Frameworks/Sparkle.framework'
    (sparkle_root / 'Versions/Current').symlink_to('B')
    (sparkle_root / 'Sparkle').symlink_to('Versions/Current/Sparkle')
    resources = app / "Contents/Resources"
    (resources / "guest").mkdir(parents=True, exist_ok=True)
    (resources / "guest/cch-guestd").write_bytes(b'\x7fELF' + b'\0' * 16)
    (resources / "runtime-manifest.json").write_text("{}")
    shutil.copy2(source / "app/Resources/Packages.gz", resources)
    (resources / "guest-files").mkdir()
    for resource in ("cch-provision.sh", "cch-packages", "cch-guestd-launch", "cch-guestd.service"):
        (resources / "guest-files" / resource).touch()
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '0.1.1'}))
    base_line = f"{'a' * 64}  cchouse-base-v0.1.1-arm64.tar.zst\n"

    def run(case, **overrides):
        out = temp / case
        out.mkdir()
        if not overrides.get('TEST_NO_SUMS'):
            (out / 'SHA256SUMS').write_text(base_line)
        events = temp / f'{case}.events'
        events.touch()
        environment = dict(os.environ, PATH=f'{tools}:{os.environ["PATH"]}', TEST_EVENTS=str(events),
                           TEST_ROOT=str(root), CODESIGN_IDENTITY='', NOTARY_PROFILE='', CCH_ALLOW_ADHOC='')
        environment.update(overrides)
        result = subprocess.run([root / 'scripts/build-dmg.sh', 'v0.1.1', '--out', out, '--app', app],
                                env=environment, capture_output=True, text=True, timeout=15)
        return result, out, [json.loads(line) for line in events.read_text().splitlines()]

    def check_sum(out):
        assert (out / 'cchouse-v0.1.1-arm64-dev.dmg').is_file(), "standalone package must use -dev"
        assert (out / 'SHA256SUMS').read_text() == base_line, "standalone package changed release checksums"

    violation = root / 'README.md'
    violation.write_text('fixture' + '@' + 'outlook.com\n')
    result, output, events = run('privacy violation', CCH_ALLOW_ADHOC='1')
    assert result.returncode != 0 and not events and not list(output.glob('*.dmg'))
    assert 'worktree:README.md:1: personal-email' in result.stdout
    assert 'privacy audit failed; packaging stopped' in result.stderr
    assert {file.name for file in output.iterdir()} == {'SHA256SUMS'}
    assert (output / 'SHA256SUMS').read_text() == base_line
    violation.unlink()

    def assert_bundle_blocked(case, prefix, path, kind, value, **env):
        result, output, events = run(case, CCH_ALLOW_ADHOC='1', **env)
        assert result.returncode != 0, (case, result.stderr)
        assert any(line.startswith(f'{prefix}:{path}:') and line.endswith(f': {kind}')
                   for line in result.stdout.splitlines()), result.stdout
        assert value not in result.stdout + result.stderr
        assert 'staged App privacy audit failed' in result.stderr
        assert any(event[0] == 'ditto' for event in events)
        assert not any(event[0] in ('hdiutil', 'xcrun') or event[:2] == ['codesign', '--force'] for event in events)
        assert {file.name for file in output.iterdir()} == {'SHA256SUMS'}
        assert (output / 'SHA256SUMS').read_text() == base_line

    sample_home = '/Users/' + 'bundle-fixture/private'
    resource = 'Contents/Resources/note.txt'
    (app / resource).write_text(sample_home)
    assert_bundle_blocked('bundle text', 'bundle', resource, 'personal-home-path', sample_home)
    (app / resource).unlink()
    localized = 'Contents/Resources/Localizable.strings'
    (app / localized).write_text(sample_home, encoding='utf-16')
    assert_bundle_blocked('UTF-16 text', 'bundle', localized, 'personal-home-path', sample_home)
    (app / localized).unlink()
    password = 'Q9rx' * 8
    settings = 'Contents/Resources/settings.plist'
    (app / settings).write_bytes(plistlib.dumps({'Settings': [{'password': password}]}, fmt=plistlib.FMT_BINARY))
    assert_bundle_blocked('binary plist', 'bundle', settings, 'credential', password)
    (app / settings).unlink()
    token = 'ghp_' + 's' * 24
    helper = 'Contents/Resources/bin/cch'
    (app / helper).write_bytes(bytes.fromhex('cffaedfe') + b'\0' + token.encode() + b'\0')
    assert_bundle_blocked('Mach-O strings', 'bundle strings', helper, 'credential', token)
    (app / helper).write_bytes(macho_stub)
    assert_bundle_blocked('staged copy', 'bundle', 'Contents/Resources/copy-note.txt',
                          'personal-home-path', sample_home, TEST_LEAK_AFTER_COPY='1')

    identity = 'Developer ID Application: Fixture'
    for case, config in [
        ('default rejected', {}),
        ('profile only', {'NOTARY_PROFILE': 'fixture-notary'}),
        ('ad-hoc with profile', {'CODESIGN_IDENTITY': '-', 'NOTARY_PROFILE': 'fixture-notary', 'CCH_ALLOW_ADHOC': '1'}),
        ('wrong identity', {'CODESIGN_IDENTITY': 'Apple Development: Fixture', 'NOTARY_PROFILE': 'fixture-notary'}),
        ('implicit allow', {'CCH_ALLOW_ADHOC': 'true'}),
    ]:
        result, output, events = run(case, **config)
        assert result.returncode != 0 and not list(output.glob('*.dmg')), (case, result.stderr)
        assert (output / 'SHA256SUMS').read_text() == base_line
        assert not any(event[0] in ('codesign', 'hdiutil', 'xcrun') for event in events), events

    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '0.1.0'}))
    result, output, events = run('stale version', CCH_ALLOW_ADHOC='1')
    assert result.returncode != 0 and 'stale app bundle' in result.stderr, (result.returncode, result.stderr)
    assert not list(output.glob('*.dmg')) and not any(e[0] in ('ditto', 'hdiutil', 'xcrun') for e in events)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '0.1.1'}))

    result, output, events = run('adhoc', CCH_ALLOW_ADHOC='1')
    assert result.returncode == 0, result.stderr
    assert all(event[0] not in ('xcrun', 'spctl') for event in events)
    sign_events = [event for event in events if event[:2] == ['codesign', '--force']]
    assert all('--options' not in event and 'runtime' not in event for event in sign_events), sign_events
    signed_targets = [event[-1] for event in sign_events]
    assert sum('--timestamp=none' in event for event in events) == 8, events
    assert [
        Path(t).name for t in signed_targets
    ] == ['cch', 'cch-nethelper', 'xray', 'Autoupdate', 'Updater.app', 'Sparkle.framework', 'cchouse.app', 'cchouse-v0.1.1-arm64-dev.dmg'], signed_targets
    check_sum(output)

    for case, config in [
        ('developer-id refused', {'CODESIGN_IDENTITY': identity, 'CCH_ALLOW_ADHOC': '1'}),
        ('notarization refused', {'NOTARY_PROFILE': 'fixture-notary', 'CCH_ALLOW_ADHOC': '1'}),
    ]:
        result, output, events = run(case, **config)
        assert result.returncode != 0 and not list(output.glob('*.dmg')), (case, result)
        assert not events and (output / 'SHA256SUMS').read_text() == base_line

    result, output, events = run('fresh-output', CCH_ALLOW_ADHOC='1', TEST_NO_SUMS='1')
    assert result.returncode == 0 and not (output / 'SHA256SUMS').exists(), result

    # Live dyld smoke check when an ad-hoc app/build/cchouse.app has been built locally:
    # confirm Sparkle.framework loads without SIGABRT / Team ID mismatch and AppDelegate runs.
    built_app = source / 'app/build/cchouse.app'
    built_bin = built_app / 'Contents/MacOS/cchouse'

    def check_launch(built_bin):
        old_home = temp / 'layout2-home'
        old_home.mkdir(exist_ok=True)
        (old_home / 'layout-version').write_text('2\n')
        (old_home / 'sentinel').write_text('preserve me\n')
        log_path = temp / 'launch.log'
        launch_env = dict(os.environ, CCHOUSE_HOME=str(old_home), CCH_BACKGROUND='1')
        launch_env.pop('CCH_LAUNCHED_BY_CLI', None)
        with log_path.open('wb') as stream:
            proc = subprocess.Popen(
                [str(built_bin)],
                env=launch_env,
                stdout=stream,
                stderr=stream,
                start_new_session=True,
            )
            # The background layout guard exits on its own. On macOS signalling its
            # already empty group can report EPERM and hide the actual launch log.
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    if proc.poll() is None:
                        raise
                proc.wait(timeout=5)
                raise AssertionError(f'built app did not exit: {log_path.read_text(errors="replace")}')
        launch_log = log_path.read_text(errors='replace')
        assert proc.returncode == 1 and 'refusing data root' in launch_log, (
            f'built cchouse.app failed to load Sparkle.framework and reach AppDelegate '
            f'(rc={proc.returncode}): {launch_log}'
        )
        assert 'different Team IDs' not in launch_log and 'Library Validation' not in launch_log, launch_log
        assert (old_home / 'sentinel').read_text() == 'preserve me\n'

    # The layout guard can log and exit immediately. A failed startup must still show its log.
    probe = temp / 'probe'
    probe.write_text('#!/bin/sh\necho "refusing data root" >&2\nexit 1\n')
    probe.chmod(0o700)
    check_launch(probe)
    probe.write_text('#!/bin/sh\necho "dyld: launch failed" >&2\nexit 1\n')
    try:
        check_launch(probe)
    except AssertionError as error:
        assert 'dyld: launch failed' in str(error), error
    else:
        raise AssertionError('launch failure was ignored')
    if built_bin.is_file():
        check_launch(built_bin)
print('PASS standalone DMG suffix, checksum isolation, privacy and signing gates')
PY
