#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
verify = root / 'scripts/verify-release-base.sh'
assert verify.is_file(), 'RED Issue #1: scheduled release archive has no allocation verification entry point'
with tempfile.TemporaryDirectory(prefix='cch-base-verify-') as name:
    work = Path(name)
    fixture = work / '含空格 的发布目录'
    fixture.mkdir()
    tools = work / 'bin'
    tools.mkdir()
    runner_temp = work / 'runner temp'
    runner_temp.mkdir()
    name = 'cchouse-base-v0.1.0-fixture-arm64.tar.zst'
    archive = fixture / name
    sums = fixture / 'SHA256SUMS'
    info = fixture / 'Info.plist'
    curl = tools / 'curl'
    curl.write_text('''#!/bin/bash
set -eu
while [ "$1" != --output ]; do shift; done
file="$2"; url="$3"
cp "$TEST_FIXTURE/${url##*/}" "$file"
''')
    curl.chmod(0o755)
    environment = dict(os.environ, PATH=f'{tools}:{os.environ["PATH"]}', RUNNER_TEMP=str(runner_temp), TEST_FIXTURE=str(fixture))
    payload = work / 'payload'
    payload.mkdir()
    disk = payload / 'debian13-arm64.raw'
    efi = payload / 'debian13-arm64.efi'
    efi.write_bytes(b'EFI')
    manifest = payload / 'manifest.json'

    def make_archive(dense):
        # APFS may allocate small seek gaps densely, even though no bytes were written there.
        size = 24 * 1024**2 + 1
        with disk.open('wb') as stream:
            if dense:
                # Non-zero data ensures the sparse-preserving extractor cannot turn these blocks into holes.
                for _ in range(24):
                    stream.write(b'a' * 1024**2)
                stream.write(b'b')
            else:
                stream.seek(size - 1)
                stream.write(b'b')
        metadata = {
            'name': 'debian13-arm64', 'version': 'v0.1.0-fixture', 'arch': 'arm64',
            'disk': {'file': disk.name, 'size_bytes': size, 'sha256': hashlib.sha256(disk.read_bytes()).hexdigest()},
            'efi': {'file': efi.name, 'sha256': hashlib.sha256(efi.read_bytes()).hexdigest()},
            'release_policy': {'host_ssh_keys_included': False, 'claude_code_baked': False},
        }
        manifest.write_text(json.dumps(metadata))
        tar = subprocess.check_output(['/usr/bin/tar', '-c', '--format', 'pax', '--no-mac-metadata',
                                       '-f', '-', '-C', payload, manifest.name, disk.name, efi.name])
        archive.write_bytes(subprocess.check_output(['zstd', '-qc'], input=tar))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        sums.write_text(f'{digest}  {name}\n')
        info.write_bytes(plistlib.dumps({
            'CCHBaseURL': f'https://github.com/nana-fox/cchouse/releases/download/v0.1.0-fixture/{name}',
            'CCHBaseSHA256': digest,
        }))

    def run():
        result = subprocess.run(['bash', verify, info], env=environment, capture_output=True, text=True, timeout=30)
        assert not list(runner_temp.iterdir()), result.stderr
        return result

    make_archive(False)
    result = run()
    assert result.returncode == 0 and 'st_blocks=' in result.stdout and 'du -sk=' in result.stdout, result.stdout + result.stderr
    with archive.open('ab') as stream:
        stream.write(b'changed after publishing')
    result = run()
    assert result.returncode != 0 and 'archive SHA256 verification failed' in result.stderr, result.stderr
    sums.write_text(f'{"0" * 64}  {name}\n')
    result = run()
    assert result.returncode != 0 and 'published SHA-256 disagrees' in result.stderr, result.stderr
    make_archive(True)
    result = run()
    assert result.returncode != 0 and 'allocation exceeds' in result.stderr, result.stderr
    # Run the production smoke wrapper with the same archive passed to the three App
    # scenarios and the official XCTest. No mock release shell can claim the XCTest ran.
    make_archive(False)
    smoke_scripts = work / 'smoke' / 'scripts'
    smoke_scripts.mkdir(parents=True)
    shutil.copy2(root / 'scripts/release-smoke.sh', smoke_scripts)
    mounted = work / 'fixture.app' / 'Contents'
    (mounted / 'MacOS').mkdir(parents=True)
    shutil.copy2(info, mounted / 'Info.plist')
    binary = mounted / 'MacOS/cchouse'
    binary.write_text("""#!/bin/bash
set -eu
[ "$1" = --release-base-smoke ]
cmp "$2" "$TEST_FIXTURE/${2##*/}"
printf 'PASS %s\n' "$3"
""")
    binary.chmod(0o755)
    test_driver = smoke_scripts / 'ci-native.sh'
    test_driver.write_text("""#!/bin/bash
set -eu
[ "$1" = app-base ]
archive="$CCH_OFFICIAL_BASE_ARCHIVE"
cmp "$archive" "$TEST_FIXTURE/${archive##*/}"
[ "$CCH_OFFICIAL_BASE_SHA256" = "$(shasum -a 256 <"$archive" | awk '{print $1}')" ]
echo raw-XCTest-log
[ "${OFFICIAL_FAIL:-0}" = 0 ]
""")
    cmd = ['bash', smoke_scripts / 'release-smoke.sh', mounted.parent]
    result = subprocess.run(cmd, env=environment, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, result
    assert result.stdout.splitlines() == ['PASS fresh', 'PASS outdated', 'PASS retain', 'PASS testOfficialArchiveInstallsSparse']
    result = subprocess.run(cmd, env=dict(environment, OFFICIAL_FAIL='1'), capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and 'raw-XCTest-log' in result.stderr, result
    assert 'PASS testOfficialArchiveInstallsSparse' not in result.stdout, result
print('release-base-verification: pinned SHA, sparse allocation, dense rejection, and official XCTest gate passed')
PY
