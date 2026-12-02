#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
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
    shutil.copytree(*args)
elif tool == 'hdiutil' and args[0] == 'create':
    payload = Path(args[args.index('-srcfolder') + 1])
    assert (payload / 'Applications').readlink() == Path('/Applications')
    for file in ('LICENSE', 'THIRD_PARTY_NOTICES.md'):
        assert (payload / file).read_bytes() == (Path(os.environ['TEST_ROOT']) / file).read_bytes()
    Path(args[-1]).write_bytes(b'test disk image')
elif tool == 'xcrun' and args[:2] == ['stapler', 'staple']:
    with open(args[-1], 'ab') as image:
        image.write(b' stapled')
elif tool == 'codesign' and len(args) > 1 and args[1].startswith('-R='):
    assert 'anchor apple generic' in args[1] and '1.2.840.113635.100.6.1.13' in args[1]
    if os.environ.get('TEST_DENY_CERT') == '1':
        sys.exit(1)
elif tool == 'spctl':
    assert args[:5] == ['--assess', '--type', 'open', '--context', 'context:primary-signature']
    if os.environ.get('TEST_DENY_ASSESS') == '1':
        sys.exit(1)
'''

with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    tools = temp / 'tools'
    tools.mkdir()
    runner = tools / 'dispatch'
    runner.write_text(dispatcher)
    runner.chmod(0o755)
    for tool in ('uname', 'lipo', 'ditto', 'hdiutil', 'xcrun', 'codesign', 'spctl'):
        (tools / tool).symlink_to(runner)
    app = temp / 'cchouse.app'
    paths = ['Contents/MacOS/cchouse'] + [f'Contents/Resources/bin/{name}' for name in ('cch', 'cch-nethelper', 'xray')]
    for path in paths:
        binary = app / path
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_bytes(b'fixture')
    base_line = f"{'a' * 64}  cchouse-base-v0.1.1-arm64.tar.zst\n"

    def run(case, **overrides):
        out = temp / case
        out.mkdir()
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
        dmg = out / 'cchouse-v0.1.1-arm64.dmg'
        digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
        assert (out / 'SHA256SUMS').read_text() == base_line + f'{digest}  {dmg.name}\n'

    identity = 'Developer ID Application: Fixture'
    for case, config in [
        ('default rejected', {}),
        ('identity only', {'CODESIGN_IDENTITY': identity}),
        ('profile only', {'NOTARY_PROFILE': 'fixture-notary'}),
        ('ad-hoc with profile', {'CODESIGN_IDENTITY': '-', 'NOTARY_PROFILE': 'fixture-notary', 'CCH_ALLOW_ADHOC': '1'}),
        ('wrong identity', {'CODESIGN_IDENTITY': 'Apple Development: Fixture', 'NOTARY_PROFILE': 'fixture-notary'}),
        ('implicit allow', {'CCH_ALLOW_ADHOC': 'true'}),
    ]:
        result, output, events = run(case, **config)
        assert result.returncode != 0 and not list(output.glob('*.dmg')), (case, result.stderr)
        assert (output / 'SHA256SUMS').read_text() == base_line
        assert not any(event[0] in ('codesign', 'hdiutil', 'xcrun') for event in events), events

    result, output, events = run('adhoc', CCH_ALLOW_ADHOC='1')
    assert result.returncode == 0, result.stderr
    assert all(event[0] not in ('xcrun', 'spctl') for event in events)
    assert sum('--timestamp=none' in event for event in events) == 5
    check_sum(output)

    signing = {'CODESIGN_IDENTITY': identity, 'NOTARY_PROFILE': 'fixture-notary'}
    result, output, events = run('notarized', **signing)
    assert result.returncode == 0, result.stderr
    bundle_signs = [event for event in events if event[0] == 'codesign' and '--options' in event]
    assert len(bundle_signs) == 4
    assert all('--timestamp' in event and event[event.index('--options') + 1] == 'runtime' for event in bundle_signs)
    assert {Path(event[-1]).name for event in bundle_signs} == {'cchouse.app', 'cch', 'cch-nethelper', 'xray'}
    main = next(event for event in bundle_signs if event[-1].endswith('cchouse.app'))
    assert main[main.index('--entitlements') + 1].endswith('/app/Resources/cchouse.entitlements')
    assert [event[:3] for event in events if event[0] in ('xcrun', 'spctl')] == [
        ['xcrun', 'notarytool', 'submit'], ['xcrun', 'stapler', 'staple'],
        ['xcrun', 'stapler', 'validate'], ['spctl', '--assess', '--type'],
    ]
    assert '--wait' in next(event for event in events if event[:3] == ['xcrun', 'notarytool', 'submit'])
    assert any(event[0] == 'codesign' and len(event) > 2 and event[2].startswith('-R=') for event in events)
    assert (output / 'cchouse-v0.1.1-arm64.dmg').read_bytes().endswith(b' stapled')
    check_sum(output)

    result, output, _ = run('denied', TEST_DENY_ASSESS='1', **signing)
    assert result.returncode != 0 and not list(output.glob('*.dmg'))
    assert (output / 'SHA256SUMS').read_text() == base_line
    result, output, events = run('wrong certificate', TEST_DENY_CERT='1', **signing)
    assert result.returncode != 0 and not list(output.glob('*.dmg'))
    assert all(event[0] not in ('hdiutil', 'xcrun') for event in events)
print('build-dmg: default refusal, ad-hoc opt-in, Developer ID requirement, notarization order, and Gatekeeper refusal passed')
PY
